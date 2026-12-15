#import <Foundation/Foundation.h>
#import <ReplayKit/ReplayKit.h>
#import <UIKit/UIKit.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include <util/bmem.h>
#include <util/darray.h>
#include <util/platform.h>
#include <util/threading.h>

#include "ios-broadcast-protocol.h"
#include "ios-capture.h"

struct broadcast_entry {
	obs_source_t *source;
	enum ios_broadcast_kind kind;
};

static pthread_mutex_t entries_mutex = PTHREAD_MUTEX_INITIALIZER;
static DARRAY(struct broadcast_entry) entries;
static pthread_t server_thread;
static bool server_running;
static volatile int connected_clients;
static int listen_fd = -1;

static volatile int active_client = -1;

bool ios_broadcast_connected(void)
{
	return connected_clients > 0;
}

static bool read_all(int fd, void *data, size_t length)
{
	uint8_t *cursor = data;

	while (length > 0) {
		ssize_t received = recv(fd, cursor, length, 0);
		if (received <= 0)
			return false;
		cursor += received;
		length -= (size_t)received;
	}

	return true;
}

static void deliver_video(const struct obs_broadcast_header *header, uint8_t *payload)
{

	enum video_format format = VIDEO_FORMAT_BGRA;
	bool full_range = true;

	if (header->format == OBS_BROADCAST_FORMAT_NV12_FULL) {
		format = VIDEO_FORMAT_NV12;
	} else if (header->format == OBS_BROADCAST_FORMAT_NV12_VIDEO) {
		format = VIDEO_FORMAT_NV12;
		full_range = false;
	}

	struct obs_source_frame frame = {0};
	frame.width = header->width;
	frame.height = header->height;
	frame.format = format;
	frame.full_range = full_range;
	frame.timestamp = os_gettime_ns();
	frame.data[0] = payload;
	frame.linesize[0] = header->stride0;

	if (format == VIDEO_FORMAT_NV12) {
		frame.data[1] = payload + (size_t)header->stride0 * header->height;
		frame.linesize[1] = header->stride1;
		video_format_get_parameters_for_format(VIDEO_CS_709, full_range ? VIDEO_RANGE_FULL : VIDEO_RANGE_PARTIAL,
						       format, frame.color_matrix, frame.color_range_min,
						       frame.color_range_max);
	}

	pthread_mutex_lock(&entries_mutex);
	for (size_t i = 0; i < entries.num; i++) {
		if (entries.array[i].kind == IOS_BROADCAST_VIDEO)
			obs_source_output_video(entries.array[i].source, &frame);
	}
	pthread_mutex_unlock(&entries_mutex);
}

static void deliver_audio(const struct obs_broadcast_header *header, uint8_t *payload)
{
	uint32_t channels = header->channels;
	uint32_t frames = header->frames;
	bool is_float = (header->flags & OBS_BROADCAST_AUDIO_FLOAT) != 0;
	bool planar = (header->flags & OBS_BROADCAST_AUDIO_PLANAR) != 0;

	struct obs_source_audio audio = {0};
	audio.frames = frames;
	audio.samples_per_sec = header->sample_rate;
	audio.speakers = channels == 1 ? SPEAKERS_MONO : SPEAKERS_STEREO;
	audio.timestamp = os_gettime_ns() - util_mul_div64(frames, 1000000000ULL, header->sample_rate);

	if (is_float && header->bits == 32) {
		audio.format = planar ? AUDIO_FORMAT_FLOAT_PLANAR : AUDIO_FORMAT_FLOAT;
		audio.data[0] = payload;
		if (planar && channels > 1)
			audio.data[1] = payload + (size_t)frames * sizeof(float);
	} else if (!is_float && header->bits == 16 && !planar) {
		audio.format = AUDIO_FORMAT_16BIT;
		audio.data[0] = payload;
	} else if (!is_float && header->bits == 16 && planar) {
		audio.format = AUDIO_FORMAT_16BIT_PLANAR;
		audio.data[0] = payload;
		if (channels > 1)
			audio.data[1] = payload + (size_t)frames * sizeof(int16_t);
	} else if (!is_float && header->bits == 32 && !planar) {
		audio.format = AUDIO_FORMAT_32BIT;
		audio.data[0] = payload;
	} else {
		return;
	}

	pthread_mutex_lock(&entries_mutex);
	for (size_t i = 0; i < entries.num; i++) {
		if (entries.array[i].kind == IOS_BROADCAST_AUDIO)
			obs_source_output_audio(entries.array[i].source, &audio);
	}
	pthread_mutex_unlock(&entries_mutex);
}

static void *client_main(void *argument)
{
	int fd = (int)(intptr_t)argument;
	struct obs_broadcast_header header;
	uint8_t *payload_buffer = NULL;
	size_t payload_capacity = 0;

	os_set_thread_name("ios-broadcast-client");

	struct timeval timeout = {.tv_sec = 15, .tv_usec = 0};
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));

	__sync_fetch_and_add(&connected_clients, 1);

	while (server_running && read_all(fd, &header, sizeof(header))) {
		if (header.magic != OBS_BROADCAST_MAGIC || header.payload > 64u * 1024u * 1024u)
			break;

		if (header.payload > payload_capacity) {
			uint8_t *grown = brealloc(payload_buffer, header.payload);
			if (!grown)
				break;
			payload_buffer = grown;
			payload_capacity = header.payload;
		}

		if (header.payload && !read_all(fd, payload_buffer, header.payload))
			break;

		if (header.type == OBS_BROADCAST_VIDEO && header.width && header.height)
			deliver_video(&header, payload_buffer);
		else if (header.type == OBS_BROADCAST_AUDIO && header.sample_rate && header.channels)
			deliver_audio(&header, payload_buffer);
	}

	__sync_fetch_and_sub(&connected_clients, 1);
	__sync_bool_compare_and_swap(&active_client, fd, -1);
	close(fd);
	bfree(payload_buffer);
	return NULL;
}

static void *server_main(void *unused)
{
	UNUSED_PARAMETER(unused);
	os_set_thread_name("ios-broadcast-server");

	while (server_running) {
		int fd = socket(AF_INET, SOCK_STREAM, 0);
		if (fd < 0) {
			os_sleep_ms(1000);
			continue;
		}

		int one = 1;
		setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

		struct sockaddr_in addr;
		memset(&addr, 0, sizeof(addr));
		addr.sin_family = AF_INET;
		addr.sin_port = htons(OBS_BROADCAST_PORT);
		addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

		if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 4) != 0) {
			blog(LOG_WARNING, "[ios-capture] cannot listen for the screen broadcast extension");
			close(fd);
			os_sleep_ms(2000);
			continue;
		}

		listen_fd = fd;

		while (server_running) {
			int client = accept(fd, NULL, NULL);
			if (client < 0)
				break;

			setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
			setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

			int previous = active_client;
			if (previous >= 0)
				shutdown(previous, SHUT_RDWR);
			active_client = client;

			pthread_attr_t attributes;
			pthread_attr_init(&attributes);
			pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);

			pthread_t thread;
			if (pthread_create(&thread, &attributes, client_main, (void *)(intptr_t)client) != 0) {
				__sync_bool_compare_and_swap(&active_client, client, -1);
				close(client);
			}
			pthread_attr_destroy(&attributes);
		}

		close(fd);
		listen_fd = -1;
	}

	return NULL;
}

void ios_broadcast_register(obs_source_t *source, enum ios_broadcast_kind kind)
{
	pthread_mutex_lock(&entries_mutex);
	struct broadcast_entry entry = {source, kind};
	da_push_back(entries, &entry);

	if (!server_running) {
		server_running = true;
		if (pthread_create(&server_thread, NULL, server_main, NULL) != 0)
			server_running = false;
	}
	pthread_mutex_unlock(&entries_mutex);
}

void ios_broadcast_unregister(obs_source_t *source)
{
	pthread_mutex_lock(&entries_mutex);
	for (size_t i = 0; i < entries.num; i++) {
		if (entries.array[i].source == source) {
			da_erase(entries, i);
			break;
		}
	}
	pthread_mutex_unlock(&entries_mutex);
}

static UIWindow *key_window(void)
{
	for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
		if (![scene isKindOfClass:[UIWindowScene class]])
			continue;
		for (UIWindow *window in ((UIWindowScene *)scene).windows) {
			if (window.isKeyWindow)
				return window;
		}
	}

	for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
		if ([scene isKindOfClass:[UIWindowScene class]]) {
			UIWindow *first = ((UIWindowScene *)scene).windows.firstObject;
			if (first)
				return first;
		}
	}
	return nil;
}

void ios_broadcast_launch_picker(void)
{
	dispatch_async(dispatch_get_main_queue(), ^{
		UIWindow *window = key_window();
		if (!window)
			return;

		RPSystemBroadcastPickerView *picker =
			[[RPSystemBroadcastPickerView alloc] initWithFrame:CGRectMake(0, 0, 44, 44)];
		picker.preferredExtension = @OBS_BROADCAST_EXTENSION_ID;
		picker.showsMicrophoneButton = NO;
		picker.alpha = 0.011;
		[window addSubview:picker];

		for (UIView *view in picker.subviews) {
			if ([view isKindOfClass:[UIButton class]])
				[(UIButton *)view sendActionsForControlEvents:UIControlEventTouchUpInside];
		}

		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
			[picker removeFromSuperview];
		});
	});
}
