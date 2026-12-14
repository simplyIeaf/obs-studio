#include "android-capture.h"

#include <camera/NdkCameraManager.h>
#include <media/NdkImageReader.h>
#include <media-io/video-io.h>
#include <util/darray.h>
#include <util/dstr.h>
#include <util/platform.h>
#include <util/threading.h>

#include <stdio.h>

struct android_camera {
	obs_source_t *source;
	ACameraManager *manager;
	ACameraDevice *device;
	AImageReader *reader;
	ACaptureSessionOutputContainer *outputs;
	ACaptureSessionOutput *output;
	ACameraOutputTarget *target;
	ACaptureRequest *request;
	ACameraCaptureSession *session;
	ACameraDevice_StateCallbacks device_callbacks;
	ACameraCaptureSession_stateCallbacks session_callbacks;
	uint8_t *buffer;
	size_t buffer_size;
};

static void device_lost(void *context, ACameraDevice *device)
{
	UNUSED_PARAMETER(context);
	UNUSED_PARAMETER(device);
	blog(LOG_WARNING, "[android-capture] Camera disconnected");
}

static void device_error(void *context, ACameraDevice *device, int error)
{
	UNUSED_PARAMETER(context);
	UNUSED_PARAMETER(device);
	blog(LOG_WARNING, "[android-capture] Camera error %d", error);
}

static void session_state(void *context, ACameraCaptureSession *session)
{
	UNUSED_PARAMETER(context);
	UNUSED_PARAMETER(session);
}

static void copy_plane(uint8_t *dst, const uint8_t *src, int width, int height, int row_stride, int pixel_stride)
{
	for (int y = 0; y < height; y++) {
		const uint8_t *line = src + (size_t)y * row_stride;

		if (pixel_stride == 1) {
			memcpy(dst, line, width);
		} else {
			for (int x = 0; x < width; x++)
				dst[x] = line[x * pixel_stride];
		}
		dst += width;
	}
}

static void on_camera_image(void *context, AImageReader *reader)
{
	struct android_camera *camera = context;
	AImage *image = NULL;

	if (AImageReader_acquireLatestImage(reader, &image) != AMEDIA_OK || !image)
		return;

	int32_t width = 0;
	int32_t height = 0;
	AImage_getWidth(image, &width);
	AImage_getHeight(image, &height);

	int chroma_width = (width + 1) / 2;
	int chroma_height = (height + 1) / 2;
	size_t luma_size = (size_t)width * height;
	size_t chroma_size = (size_t)chroma_width * chroma_height;
	size_t size = luma_size + chroma_size * 2;

	if (size > camera->buffer_size) {
		camera->buffer = brealloc(camera->buffer, size);
		camera->buffer_size = size;
	}

	uint8_t *planes[3] = {camera->buffer, camera->buffer + luma_size, camera->buffer + luma_size + chroma_size};
	bool valid = true;

	for (int i = 0; i < 3; i++) {
		uint8_t *data = NULL;
		int length = 0;
		int32_t row_stride = 0;
		int32_t pixel_stride = 0;

		AImage_getPlaneRowStride(image, i, &row_stride);
		AImage_getPlanePixelStride(image, i, &pixel_stride);
		if (AImage_getPlaneData(image, i, &data, &length) != AMEDIA_OK || !data) {
			valid = false;
			break;
		}

		copy_plane(planes[i], data, i ? chroma_width : width, i ? chroma_height : height, row_stride,
			   pixel_stride);
	}

	if (valid) {
		struct obs_source_frame2 frame = {
			.data = {planes[0], planes[1], planes[2]},
			.linesize = {(uint32_t)width, (uint32_t)chroma_width, (uint32_t)chroma_width},
			.width = (uint32_t)width,
			.height = (uint32_t)height,
			.format = VIDEO_FORMAT_I420,
			.range = VIDEO_RANGE_FULL,
			.timestamp = os_gettime_ns(),
		};

		video_format_get_parameters_for_format(VIDEO_CS_601, VIDEO_RANGE_FULL, VIDEO_FORMAT_I420,
						       frame.color_matrix, frame.color_range_min, frame.color_range_max);
		obs_source_output_video2(camera->source, &frame);
	}

	AImage_delete(image);
}

static void camera_stop(struct android_camera *camera)
{
	if (camera->session) {
		ACameraCaptureSession_stopRepeating(camera->session);
		ACameraCaptureSession_close(camera->session);
	}
	if (camera->request)
		ACaptureRequest_free(camera->request);
	if (camera->target)
		ACameraOutputTarget_free(camera->target);
	if (camera->outputs)
		ACaptureSessionOutputContainer_free(camera->outputs);
	if (camera->output)
		ACaptureSessionOutput_free(camera->output);
	if (camera->device)
		ACameraDevice_close(camera->device);
	if (camera->reader) {
		AImageReader_setImageListener(camera->reader, NULL);
		AImageReader_delete(camera->reader);
	}

	camera->session = NULL;
	camera->request = NULL;
	camera->target = NULL;
	camera->outputs = NULL;
	camera->output = NULL;
	camera->device = NULL;
	camera->reader = NULL;
}

static int auto_rotation(struct android_camera *camera, const char *id)
{
	ACameraMetadata *metadata = NULL;
	ACameraMetadata_const_entry entry;
	int sensor = 0;
	bool front = false;

	if (ACameraManager_getCameraCharacteristics(camera->manager, id, &metadata) != ACAMERA_OK)
		return 0;

	if (ACameraMetadata_getConstEntry(metadata, ACAMERA_SENSOR_ORIENTATION, &entry) == ACAMERA_OK)
		sensor = entry.data.i32[0];
	if (ACameraMetadata_getConstEntry(metadata, ACAMERA_LENS_FACING, &entry) == ACAMERA_OK)
		front = entry.data.u8[0] == ACAMERA_LENS_FACING_FRONT;
	ACameraMetadata_free(metadata);

	int display = android_jni_display_rotation();
	return front ? (sensor + display) % 360 : (sensor - display + 360) % 360;
}

static bool first_camera_id(ACameraManager *manager, struct dstr *id)
{
	ACameraIdList *list = NULL;
	bool found = false;

	if (ACameraManager_getCameraIdList(manager, &list) == ACAMERA_OK && list->numCameras > 0) {
		dstr_copy(id, list->cameraIds[0]);
		found = true;
	}

	if (list)
		ACameraManager_deleteCameraIdList(list);
	return found;
}

static pthread_mutex_t cameras_mutex = PTHREAD_MUTEX_INITIALIZER;
static DARRAY(struct android_camera *) cameras;

void android_camera_permission_granted(void)
{
	pthread_mutex_lock(&cameras_mutex);
	for (size_t i = 0; i < cameras.num; i++) {
		struct android_camera *camera = cameras.array[i];
		if (camera->device)
			continue;

		obs_source_t *source = obs_source_get_ref(camera->source);
		if (!source)
			continue;

		obs_source_update(source, NULL);
		obs_source_release(source);
	}
	pthread_mutex_unlock(&cameras_mutex);
}

static void camera_start(struct android_camera *camera, obs_data_t *settings)
{
	struct dstr id = {0};
	int width = 0;
	int height = 0;

	camera_stop(camera);

	if (!android_jni_has_permission(true)) {
		android_jni_ask_permission(true);
		goto done;
	}

	dstr_copy(&id, obs_data_get_string(settings, "camera"));
	if (dstr_is_empty(&id) && !first_camera_id(camera->manager, &id))
		goto done;

	if (sscanf(obs_data_get_string(settings, "resolution"), "%dx%d", &width, &height) != 2) {
		width = 1280;
		height = 720;
	}

	if (ACameraManager_openCamera(camera->manager, id.array, &camera->device_callbacks, &camera->device) !=
	    ACAMERA_OK) {
		blog(LOG_WARNING, "[android-capture] Failed to open camera %s", id.array);
		camera->device = NULL;
		goto done;
	}

	if (AImageReader_new(width, height, AIMAGE_FORMAT_YUV_420_888, 4, &camera->reader) != AMEDIA_OK) {
		camera->reader = NULL;
		camera_stop(camera);
		goto done;
	}

	AImageReader_ImageListener listener = {.context = camera, .onImageAvailable = on_camera_image};
	AImageReader_setImageListener(camera->reader, &listener);

	ANativeWindow *window = NULL;
	AImageReader_getWindow(camera->reader, &window);

	if (ACaptureSessionOutput_create(window, &camera->output) != ACAMERA_OK ||
	    ACaptureSessionOutputContainer_create(&camera->outputs) != ACAMERA_OK ||
	    ACaptureSessionOutputContainer_add(camera->outputs, camera->output) != ACAMERA_OK ||
	    ACameraOutputTarget_create(window, &camera->target) != ACAMERA_OK ||
	    ACameraDevice_createCaptureRequest(camera->device, TEMPLATE_RECORD, &camera->request) != ACAMERA_OK ||
	    ACaptureRequest_addTarget(camera->request, camera->target) != ACAMERA_OK ||
	    ACameraDevice_createCaptureSession(camera->device, camera->outputs, &camera->session_callbacks,
					       &camera->session) != ACAMERA_OK ||
	    ACameraCaptureSession_setRepeatingRequest(camera->session, NULL, 1, &camera->request, NULL) != ACAMERA_OK) {
		blog(LOG_WARNING, "[android-capture] Failed to start camera %s at %dx%d", id.array, width, height);
		camera_stop(camera);
		goto done;
	}

	int rotation = (int)obs_data_get_int(settings, "rotation");
	obs_source_set_async_rotation(camera->source, rotation < 0 ? auto_rotation(camera, id.array) : rotation);

done:
	dstr_free(&id);
}

static const char *camera_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("AndroidCamera");
}

static void camera_defaults(obs_data_t *settings)
{
	obs_data_set_default_string(settings, "resolution", "1280x720");
	obs_data_set_default_int(settings, "rotation", -1);
}

static void camera_update(void *data, obs_data_t *settings)
{
	camera_start(data, settings);
}

static void *camera_create(obs_data_t *settings, obs_source_t *source)
{
	struct android_camera *camera = bzalloc(sizeof(*camera));
	camera->source = source;
	camera->manager = ACameraManager_create();
	camera->device_callbacks.context = camera;
	camera->device_callbacks.onDisconnected = device_lost;
	camera->device_callbacks.onError = device_error;
	camera->session_callbacks.context = camera;
	camera->session_callbacks.onClosed = session_state;
	camera->session_callbacks.onReady = session_state;
	camera->session_callbacks.onActive = session_state;
	pthread_mutex_lock(&cameras_mutex);
	da_push_back(cameras, &camera);
	pthread_mutex_unlock(&cameras_mutex);
	camera_start(camera, settings);
	return camera;
}

static void camera_destroy(void *data)
{
	struct android_camera *camera = data;
	pthread_mutex_lock(&cameras_mutex);
	da_erase_item(cameras, &camera);
	pthread_mutex_unlock(&cameras_mutex);
	camera_stop(camera);
	ACameraManager_delete(camera->manager);
	bfree(camera->buffer);
	bfree(camera);
}

static bool camera_restart(obs_properties_t *properties, obs_property_t *property, void *data)
{
	UNUSED_PARAMETER(properties);
	UNUSED_PARAMETER(property);
	struct android_camera *camera = data;
	obs_data_t *settings = obs_source_get_settings(camera->source);
	camera_start(camera, settings);
	obs_data_release(settings);
	return false;
}

static void add_cameras(ACameraManager *manager, obs_property_t *property)
{
	ACameraIdList *list = NULL;

	if (ACameraManager_getCameraIdList(manager, &list) != ACAMERA_OK)
		return;

	for (int i = 0; i < list->numCameras; i++) {
		ACameraMetadata *metadata = NULL;
		ACameraMetadata_const_entry entry;
		const char *key = "Camera.External";

		if (ACameraManager_getCameraCharacteristics(manager, list->cameraIds[i], &metadata) != ACAMERA_OK)
			continue;

		if (ACameraMetadata_getConstEntry(metadata, ACAMERA_LENS_FACING, &entry) == ACAMERA_OK) {
			if (entry.data.u8[0] == ACAMERA_LENS_FACING_BACK)
				key = "Camera.Back";
			else if (entry.data.u8[0] == ACAMERA_LENS_FACING_FRONT)
				key = "Camera.Front";
		}
		ACameraMetadata_free(metadata);

		struct dstr label = {0};
		dstr_copy(&label, obs_module_text(key));
		dstr_replace(&label, "%s", list->cameraIds[i]);
		obs_property_list_add_string(property, label.array, list->cameraIds[i]);
		dstr_free(&label);
	}

	ACameraManager_deleteCameraIdList(list);
}

static obs_properties_t *camera_properties(void *data)
{
	struct android_camera *camera = data;
	obs_properties_t *properties = obs_properties_create();

	obs_property_t *devices = obs_properties_add_list(properties, "camera", obs_module_text("Camera.Device"),
							  OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
	if (camera)
		add_cameras(camera->manager, devices);

	obs_property_t *resolutions = obs_properties_add_list(properties, "resolution",
							      obs_module_text("Camera.Resolution"),
							      OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
	static const char *sizes[] = {"640x480", "1280x720", "1920x1080", "3840x2160"};
	for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++)
		obs_property_list_add_string(resolutions, sizes[i], sizes[i]);

	obs_property_t *rotation = obs_properties_add_list(properties, "rotation", obs_module_text("Camera.Rotation"),
							   OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
	obs_property_list_add_int(rotation, obs_module_text("Camera.Rotation.Auto"), -1);
	obs_property_list_add_int(rotation, "0°", 0);
	obs_property_list_add_int(rotation, "90°", 90);
	obs_property_list_add_int(rotation, "180°", 180);
	obs_property_list_add_int(rotation, "270°", 270);

	obs_properties_add_button2(properties, "restart", obs_module_text("Restart"), camera_restart, camera);
	return properties;
}

struct obs_source_info android_camera_info = {
	.id = "android_camera",
	.type = OBS_SOURCE_TYPE_INPUT,
	.output_flags = OBS_SOURCE_ASYNC_VIDEO | OBS_SOURCE_DO_NOT_DUPLICATE,
	.get_name = camera_name,
	.create = camera_create,
	.destroy = camera_destroy,
	.update = camera_update,
	.get_defaults = camera_defaults,
	.get_properties = camera_properties,
	.icon_type = OBS_ICON_TYPE_CAMERA,
};
