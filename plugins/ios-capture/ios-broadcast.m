#import <Accelerate/Accelerate.h>
#import <Foundation/Foundation.h>
#import <ReplayKit/ReplayKit.h>
#import <UIKit/UIKit.h>

#include <arpa/inet.h>
#include <dlfcn.h>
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
#include "ios-surface.h"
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
static volatile int active_audio_client = -1;

#define MAX_SNAPSHOT 8

struct source_snapshot {
	obs_source_t *sources[MAX_SNAPSHOT];
	size_t count;
};

static void snapshot_sources(struct source_snapshot *snapshot, enum ios_broadcast_kind kind, bool include_video_fallback)
{
	snapshot->count = 0;

	pthread_mutex_lock(&entries_mutex);
	bool has_kind = false;
	for (size_t i = 0; i < entries.num; i++) {
		if (entries.array[i].kind == kind)
			has_kind = true;
	}
	for (size_t i = 0; i < entries.num && snapshot->count < MAX_SNAPSHOT; i++) {
		if (entries.array[i].kind == kind || (include_video_fallback && !has_kind &&
						      entries.array[i].kind == IOS_BROADCAST_VIDEO)) {
			obs_source_t *ref = obs_source_get_ref(entries.array[i].source);
			if (ref)
				snapshot->sources[snapshot->count++] = ref;
		}
	}
	pthread_mutex_unlock(&entries_mutex);
}

static void release_snapshot(struct source_snapshot *snapshot)
{
	for (size_t i = 0; i < snapshot->count; i++)
		obs_source_release(snapshot->sources[i]);
	snapshot->count = 0;
}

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

#define SYNC_DELAY_MIN_NS 100000000ULL
#define SYNC_DELAY_MAX_NS 400000000ULL
#define SYNC_DELAY_MARGIN_NS 50000000ULL
#define SYNC_DECAY_WINDOW_NS 30000000000ULL

static pthread_mutex_t sync_mutex = PTHREAD_MUTEX_INITIALIZER;
static uint64_t sync_delay_ns = SYNC_DELAY_MIN_NS;
static uint64_t sync_window_start_ns;
static uint64_t sync_window_max_ns;

static uint64_t sync_delay(void)
{
	pthread_mutex_lock(&sync_mutex);
	uint64_t delay = sync_delay_ns;
	pthread_mutex_unlock(&sync_mutex);
	return delay;
}

static void sync_observe_latency(uint64_t latency)
{
	uint64_t now = os_gettime_ns();

	pthread_mutex_lock(&sync_mutex);

	if (!sync_window_start_ns)
		sync_window_start_ns = now;

	if (latency > sync_window_max_ns)
		sync_window_max_ns = latency;

	if (latency + SYNC_DELAY_MARGIN_NS / 2 > sync_delay_ns) {
		uint64_t target = latency + SYNC_DELAY_MARGIN_NS;
		sync_delay_ns = target > SYNC_DELAY_MAX_NS ? SYNC_DELAY_MAX_NS : target;
		sync_window_start_ns = now;
		sync_window_max_ns = latency;
		blog(LOG_INFO, "[ios-broadcast] audio latency %llu ms, sync delay now %llu ms",
		     (unsigned long long)(latency / 1000000ULL), (unsigned long long)(sync_delay_ns / 1000000ULL));
	} else if (now - sync_window_start_ns > SYNC_DECAY_WINDOW_NS) {
		uint64_t target = sync_window_max_ns + SYNC_DELAY_MARGIN_NS + SYNC_DELAY_MARGIN_NS / 2;
		if (target < SYNC_DELAY_MIN_NS)
			target = SYNC_DELAY_MIN_NS;
		if (target < sync_delay_ns)
			sync_delay_ns = target;
		sync_window_start_ns = now;
		sync_window_max_ns = 0;
	}

	pthread_mutex_unlock(&sync_mutex);
}

static uint64_t resolve_timestamp(const struct obs_broadcast_header *header, uint64_t offset_ns, bool audio)
{
	uint64_t now = os_gettime_ns();
	uint64_t sent = ((uint64_t)header->timestamp_high << 32) | header->timestamp_low;
	uint64_t timestamp;

	if (!sent) {
		timestamp = now > offset_ns ? now - offset_ns : now;
	} else {
		uint64_t difference = sent > now ? sent - now : now - sent;
		if (difference > 1500000000ULL) {
			timestamp = now > offset_ns ? now - offset_ns : now;
		} else {
			timestamp = sent;
			if (audio && now > sent)
				sync_observe_latency(now - sent);
		}
	}

	return timestamp + sync_delay();
}

struct rotate_buffer {
	uint8_t *data;
	size_t capacity;
};

static uint32_t fitted_width;
static uint32_t fitted_height;

static bool fit_item(obs_scene_t *scene, obs_sceneitem_t *item, void *param)
{
	UNUSED_PARAMETER(scene);
	const struct obs_video_info *info = param;
	obs_source_t *source = obs_sceneitem_get_source(item);

	if (source && strcmp(obs_source_get_id(source), "ios_screen_capture") == 0) {
		struct vec2 bounds = {(float)info->base_width, (float)info->base_height};
		struct vec2 position = {bounds.x * 0.5f, bounds.y * 0.5f};

		obs_sceneitem_set_rot(item, 0.0f);
		obs_sceneitem_set_alignment(item, 0);
		obs_sceneitem_set_bounds_type(item, OBS_BOUNDS_SCALE_INNER);
		obs_sceneitem_set_bounds_alignment(item, 0);
		obs_sceneitem_set_bounds(item, &bounds);
		obs_sceneitem_set_pos(item, &position);
	}

	return true;
}

static bool fit_scene(void *param, obs_source_t *scene_source)
{
	obs_scene_t *scene = obs_scene_from_source(scene_source);
	if (scene)
		obs_scene_enum_items(scene, fit_item, param);
	return true;
}

static void fit_to_canvas(uint32_t width, uint32_t height)
{
	if (width == fitted_width && height == fitted_height)
		return;

	fitted_width = width;
	fitted_height = height;

	struct obs_video_info info;
	if (obs_get_video_info(&info))
		obs_enum_scenes(fit_scene, &info);
}

static void output_planes(const struct obs_broadcast_header *header, uint32_t format_id, uint32_t width,
			  uint32_t height, uint8_t *plane0, uint32_t stride0, uint8_t *plane1, uint32_t stride1)
{
	enum video_format format = VIDEO_FORMAT_BGRA;
	bool full_range = true;

	if (format_id == OBS_BROADCAST_FORMAT_NV12_FULL) {
		format = VIDEO_FORMAT_NV12;
	} else if (format_id == OBS_BROADCAST_FORMAT_NV12_VIDEO) {
		format = VIDEO_FORMAT_NV12;
		full_range = false;
	}

	fit_to_canvas(width, height);

	struct obs_source_frame frame = {0};
	frame.width = width;
	frame.height = height;
	frame.format = format;
	frame.full_range = full_range;
	frame.timestamp = resolve_timestamp(header, 0, false);
	frame.data[0] = plane0;
	frame.linesize[0] = stride0;

	if (format == VIDEO_FORMAT_NV12) {
		frame.data[1] = plane1;
		frame.linesize[1] = stride1;
		video_format_get_parameters_for_format((header->flags & OBS_BROADCAST_VIDEO_MATRIX_601) ? VIDEO_CS_601 : VIDEO_CS_709,
						       full_range ? VIDEO_RANGE_FULL : VIDEO_RANGE_PARTIAL,
						       format, frame.color_matrix, frame.color_range_min,
						       frame.color_range_max);
	}

	struct source_snapshot snapshot;
	snapshot_sources(&snapshot, IOS_BROADCAST_VIDEO, false);
	for (size_t i = 0; i < snapshot.count; i++)
		obs_source_output_video(snapshot.sources[i], &frame);
	release_snapshot(&snapshot);
}

static void deliver_video(const struct obs_broadcast_header *header, uint8_t *payload)
{
	uint32_t format = header->format & OBS_BROADCAST_FORMAT_MASK;
	uint8_t *plane1 = NULL;

	if (format != OBS_BROADCAST_FORMAT_BGRA)
		plane1 = payload + (size_t)header->stride0 * header->height;

	output_planes(header, format, header->width, header->height, payload, header->stride0, plane1,
		      header->stride1);
}

static bool grow_buffer(struct rotate_buffer *buffer, size_t size)
{
	if (size <= buffer->capacity)
		return true;

	uint8_t *grown = brealloc(buffer->data, size);
	if (!grown)
		return false;

	buffer->data = grown;
	buffer->capacity = size;
	return true;
}

static bool deliver_surface(const struct obs_broadcast_header *header, struct rotate_buffer *buffer)
{
	const struct obs_surface_api *api = obs_surface_get_api();
	if (!api)
		return false;

	void *surface = api->lookup(header->surface_id);
	if (!surface)
		return false;

	static bool logged;
	if (!logged) {
		logged = true;
		blog(LOG_INFO, "[ios-broadcast] receiving screen frames through IOSurface (%ux%u)", header->width,
		     header->height);
	}

	uint32_t format = header->format & OBS_BROADCAST_FORMAT_MASK;
	bool planar = format != OBS_BROADCAST_FORMAT_BGRA;
	bool ok = false;

	if (api->lock(surface, OBS_SURFACE_LOCK_READ_ONLY, NULL) == 0) {
		uint32_t width = (uint32_t)api->width(surface);
		uint32_t height = (uint32_t)api->height(surface);

		uint8_t *plane0 = planar ? api->plane_base_address(surface, 0) : api->base_address(surface);
		uint8_t *plane1 = planar ? api->plane_base_address(surface, 1) : NULL;
		size_t stride0 = planar ? api->plane_bytes_per_row(surface, 0) : api->bytes_per_row(surface);
		size_t stride1 = planar ? api->plane_bytes_per_row(surface, 1) : 0;

		if (plane0 && (!planar || plane1) && width && height && width == header->width &&
		    height == header->height) {
			int rotation = -1;
			if (header->orientation == 3)
				rotation = kRotate180DegreesClockwise;
			else if (header->orientation == 6)
				rotation = kRotate90DegreesCounterClockwise;
			else if (header->orientation == 8)
				rotation = kRotate90DegreesClockwise;

			if (rotation < 0) {
				output_planes(header, format, width, height, plane0, (uint32_t)stride0, plane1,
					      (uint32_t)stride1);
				ok = true;
			} else {
				bool swap = rotation != kRotate180DegreesClockwise;
				uint32_t out_width = swap ? height : width;
				uint32_t out_height = swap ? width : height;
				size_t out_stride0 = planar ? out_width : (size_t)out_width * 4;
				size_t out_stride1 = planar ? out_width : 0;
				size_t size0 = out_stride0 * out_height;
				size_t size1 = planar ? out_stride1 * (out_height / 2) : 0;

				if (grow_buffer(buffer, size0 + size1)) {
					vImage_Buffer src0 = {plane0, height, width, stride0};
					vImage_Buffer src1 = {plane1, height / 2, width / 2, stride1};
					vImage_Buffer d0 = {buffer->data, out_height, out_width, out_stride0};

					if (planar) {
						vImage_Buffer d1 = {buffer->data + size0, out_height / 2, out_width / 2,
								    out_stride1};
						vImageRotate90_Planar8(&src0, &d0, (uint8_t)rotation, 0, kvImageNoFlags);
						vImageRotate90_Planar16U(&src1, &d1, (uint8_t)rotation, 0,
									 kvImageNoFlags);
					} else {
						Pixel_8888 background = {0, 0, 0, 0};
						vImageRotate90_ARGB8888(&src0, &d0, (uint8_t)rotation, background,
									kvImageNoFlags);
					}

					output_planes(header, format, out_width, out_height, buffer->data,
						      (uint32_t)out_stride0, planar ? buffer->data + size0 : NULL,
						      (uint32_t)out_stride1);
					ok = true;
				}
			}
		}

		api->unlock(surface, OBS_SURFACE_LOCK_READ_ONLY, NULL);
	}

	CFRelease(surface);
	return ok;
}

#define AUDIO_SNAP_NS 15000000ULL
#define AUDIO_STATS_INTERVAL_NS 10000000000ULL

static uint64_t audio_expected_ns;
static uint32_t audio_expected_rate;
static uint64_t audio_stats_start_ns;
static uint64_t audio_transport_sum_ns;
static uint64_t audio_age_sum_ns;
static uint64_t audio_stats_count;
static uint64_t audio_stats_max_transport_ns;
static uint32_t audio_last_sequence;
static uint32_t audio_dropped_packets;

static uint64_t audio_timestamp(const struct obs_broadcast_header *header, uint64_t duration)
{
	uint64_t now = os_gettime_ns();
	uint64_t sent = ((uint64_t)header->timestamp_high << 32) | header->timestamp_low;
	uint64_t send_time = ((uint64_t)header->send_high << 32) | header->send_low;
	bool discontinuity = (header->flags & OBS_BROADCAST_FLAG_DISCONTINUITY) != 0;
	bool continuing = audio_expected_ns && audio_expected_rate == header->sample_rate && !discontinuity;
	uint64_t timestamp;

	if (header->sequence && audio_last_sequence && header->sequence != audio_last_sequence + 1)
		audio_dropped_packets += header->sequence - audio_last_sequence - 1;
	audio_last_sequence = header->sequence;

	uint64_t difference = sent > now ? sent - now : now - sent;
	if (sent && difference <= 1500000000ULL) {
		timestamp = sent;
		if (continuing) {
			uint64_t gap = timestamp > audio_expected_ns ? timestamp - audio_expected_ns
								      : audio_expected_ns - timestamp;
			if (gap <= AUDIO_SNAP_NS)
				timestamp = audio_expected_ns;
		}

		uint64_t end = timestamp + duration;
		if (now > end)
			sync_observe_latency(now - end);

		uint64_t transport = (send_time && now > send_time) ? now - send_time : 0;
		uint64_t age = now > end ? now - end : 0;
		audio_transport_sum_ns += transport;
		audio_age_sum_ns += age;
		audio_stats_count++;
		if (transport > audio_stats_max_transport_ns)
			audio_stats_max_transport_ns = transport;
	} else if (continuing) {
		timestamp = audio_expected_ns;
	} else {
		timestamp = now > duration ? now - duration : now;
	}

	audio_expected_ns = timestamp + duration;
	audio_expected_rate = header->sample_rate;

	if (!audio_stats_start_ns)
		audio_stats_start_ns = now;
	if (now - audio_stats_start_ns >= AUDIO_STATS_INTERVAL_NS) {
		if (audio_stats_count) {
			blog(LOG_INFO,
			     "[ios-broadcast] audio: transport avg %llu ms (max %llu ms), capture age avg %llu ms, "
			     "dropped packets %u, sync delay %llu ms",
			     (unsigned long long)(audio_transport_sum_ns / audio_stats_count / 1000000ULL),
			     (unsigned long long)(audio_stats_max_transport_ns / 1000000ULL),
			     (unsigned long long)(audio_age_sum_ns / audio_stats_count / 1000000ULL),
			     audio_dropped_packets, (unsigned long long)(sync_delay() / 1000000ULL));
		}
		audio_stats_start_ns = now;
		audio_transport_sum_ns = 0;
		audio_age_sum_ns = 0;
		audio_stats_count = 0;
		audio_stats_max_transport_ns = 0;
		audio_dropped_packets = 0;
	}

	return timestamp + sync_delay();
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

	uint64_t duration = util_mul_div64(frames, 1000000000ULL, header->sample_rate);
	audio.timestamp = audio_timestamp(header, duration);

	struct source_snapshot snapshot;
	snapshot_sources(&snapshot, IOS_BROADCAST_AUDIO, true);
	for (size_t i = 0; i < snapshot.count; i++)
		obs_source_output_audio(snapshot.sources[i], &audio);
	release_snapshot(&snapshot);
}

static void *client_main(void *argument)
{
	int fd = (int)(intptr_t)argument;
	struct obs_broadcast_header header;
	uint8_t *payload_buffer = NULL;
	size_t payload_capacity = 0;
	struct rotate_buffer rotated = {0};

	os_set_thread_name("ios-broadcast-client");

	struct timeval timeout = {.tv_sec = 15, .tv_usec = 0};
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));

	__sync_fetch_and_add(&connected_clients, 1);

	bool audio_channel = false;
	bool first = true;

	while (server_running && read_all(fd, &header, sizeof(header))) {
		if (header.magic != OBS_BROADCAST_MAGIC || header.payload > 64u * 1024u * 1024u)
			break;

		if (first) {
			first = false;
			if (header.type == OBS_BROADCAST_HELLO && header.role == OBS_BROADCAST_ROLE_AUDIO) {
				audio_channel = true;
				audio_expected_ns = 0;
				audio_last_sequence = 0;
				int previous = __sync_lock_test_and_set(&active_audio_client, fd);
				if (previous >= 0 && previous != fd)
					shutdown(previous, SHUT_RDWR);
			} else {
				int previous = __sync_lock_test_and_set(&active_client, fd);
				if (previous >= 0 && previous != fd)
					shutdown(previous, SHUT_RDWR);
			}
		}

		if (header.type == OBS_BROADCAST_HELLO)
			continue;

		if (header.type != OBS_BROADCAST_VIDEO && header.type != OBS_BROADCAST_AUDIO)
			break;

		if (header.type == OBS_BROADCAST_VIDEO &&
		    (header.width > 16384 || header.height > 16384 || header.stride0 > 262144 || header.stride1 > 262144))
			break;

		if (header.type == OBS_BROADCAST_AUDIO) {
			if (header.frames > (1u << 20) || header.channels == 0 || header.channels > 2 ||
			    header.sample_rate < 8000 || header.sample_rate > 192000 ||
			    (header.bits != 16 && header.bits != 32))
				break;
			uint64_t needed = (uint64_t)header.frames * header.channels * (header.bits / 8);
			if (header.payload < needed)
				break;
		}

		if (header.type == OBS_BROADCAST_VIDEO && !(header.format & OBS_BROADCAST_FORMAT_SURFACE) &&
		    header.width && header.height && (uint64_t)header.stride0 * header.height > header.payload)
			break;

		if (header.type == OBS_BROADCAST_VIDEO && (header.format & OBS_BROADCAST_FORMAT_SURFACE)) {
			uint8_t ack = deliver_surface(&header, &rotated) ? 1 : 0;
			if (send(fd, &ack, 1, 0) != 1)
				break;
			continue;
		}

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
	if (audio_channel)
		__sync_bool_compare_and_swap(&active_audio_client, fd, -1);
	else {
		__sync_bool_compare_and_swap(&active_client, fd, -1);
		fitted_width = 0;
		fitted_height = 0;
	}
	close(fd);
	bfree(payload_buffer);
	bfree(rotated.data);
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

			pthread_attr_t attributes;
			pthread_attr_init(&attributes);
			pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);

			pthread_t thread;
			if (pthread_create(&thread, &attributes, client_main, (void *)(intptr_t)client) != 0)
				close(client);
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
