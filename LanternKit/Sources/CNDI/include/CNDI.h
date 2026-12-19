// Minimal declarations for the parts of the NDI® SDK that Lantern uses.
//
// Lantern doesn't link the NDI library. It loads libndi at run time with
// dlopen and looks each function up by name (see NDIRuntime.swift), so the app
// builds without the SDK installed, and a missing runtime is a health state,
// not a launch failure. These types mirror Processing.NDI.structs.h /
// Processing.NDI.Recv.h from NDI SDK v5/v6; their layout must match the SDK.
//
// NDI® is a registered trademark of Vizrt NDI AB.

#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef void *LNDI_find_instance_t;
typedef void *LNDI_recv_instance_t;

typedef struct LNDI_source_t {
    const char *p_ndi_name;
    const char *p_url_address;   // a union of p_url_address / p_ip_address in the SDK
} LNDI_source_t;

typedef struct LNDI_find_create_t {
    bool show_local_sources;
    const char *p_groups;
    const char *p_extra_ips;
} LNDI_find_create_t;

enum {
    LNDI_recv_color_format_BGRX_BGRA = 0,
    LNDI_recv_color_format_UYVY_BGRA = 1,
    LNDI_recv_color_format_RGBX_RGBA = 2,
    LNDI_recv_color_format_UYVY_RGBA = 3,
    LNDI_recv_color_format_fastest = 100,
    LNDI_recv_color_format_best = 101,
};

enum {
    LNDI_recv_bandwidth_metadata_only = -10,
    LNDI_recv_bandwidth_audio_only = 10,
    LNDI_recv_bandwidth_lowest = 0,
    LNDI_recv_bandwidth_highest = 100,
};

typedef struct LNDI_recv_create_v3_t {
    LNDI_source_t source_to_connect_to;
    int32_t color_format;
    int32_t bandwidth;
    bool allow_video_fields;
    const char *p_ndi_recv_name;
} LNDI_recv_create_v3_t;

enum {
    LNDI_frame_type_none = 0,
    LNDI_frame_type_video = 1,
    LNDI_frame_type_audio = 2,
    LNDI_frame_type_metadata = 3,
    LNDI_frame_type_error = 4,
    LNDI_frame_type_status_change = 100,
};

#define LNDI_FOURCC(a, b, c, d) ((uint32_t)(uint8_t)(a) | ((uint32_t)(uint8_t)(b) << 8) | ((uint32_t)(uint8_t)(c) << 16) | ((uint32_t)(uint8_t)(d) << 24))

static const uint32_t LNDI_FourCC_UYVY = LNDI_FOURCC('U', 'Y', 'V', 'Y');
static const uint32_t LNDI_FourCC_UYVA = LNDI_FOURCC('U', 'Y', 'V', 'A');
static const uint32_t LNDI_FourCC_BGRA = LNDI_FOURCC('B', 'G', 'R', 'A');
static const uint32_t LNDI_FourCC_BGRX = LNDI_FOURCC('B', 'G', 'R', 'X');

typedef struct LNDI_video_frame_v2_t {
    int xres, yres;
    uint32_t FourCC;
    int frame_rate_N, frame_rate_D;
    float picture_aspect_ratio;
    int32_t frame_format_type;
    int64_t timecode;
    uint8_t *p_data;
    int line_stride_in_bytes;    // a union with data_size_in_bytes in the SDK
    const char *p_metadata;
    int64_t timestamp;
} LNDI_video_frame_v2_t;

// Function pointer types, matched to the SDK's exported symbols.
typedef bool (*LNDI_initialize_fn)(void);
typedef void (*LNDI_destroy_fn)(void);
typedef const char *(*LNDI_version_fn)(void);
typedef LNDI_find_instance_t (*LNDI_find_create_v2_fn)(const LNDI_find_create_t *);
typedef void (*LNDI_find_destroy_fn)(LNDI_find_instance_t);
typedef const LNDI_source_t *(*LNDI_find_get_current_sources_fn)(LNDI_find_instance_t, uint32_t *);
typedef bool (*LNDI_find_wait_for_sources_fn)(LNDI_find_instance_t, uint32_t);
typedef LNDI_recv_instance_t (*LNDI_recv_create_v3_fn)(const LNDI_recv_create_v3_t *);
typedef void (*LNDI_recv_destroy_fn)(LNDI_recv_instance_t);
// The audio and metadata pointers are passed as NULL: video only.
typedef int32_t (*LNDI_recv_capture_v3_fn)(LNDI_recv_instance_t, LNDI_video_frame_v2_t *, void *, void *, uint32_t);
typedef void (*LNDI_recv_free_video_v2_fn)(LNDI_recv_instance_t, const LNDI_video_frame_v2_t *);
typedef bool (*LNDI_recv_ptz_is_supported_fn)(LNDI_recv_instance_t);
typedef bool (*LNDI_recv_ptz_pan_tilt_speed_fn)(LNDI_recv_instance_t, float, float);
typedef bool (*LNDI_recv_ptz_zoom_speed_fn)(LNDI_recv_instance_t, float);
typedef bool (*LNDI_recv_ptz_focus_fn)(LNDI_recv_instance_t, float);
typedef bool (*LNDI_recv_ptz_auto_focus_fn)(LNDI_recv_instance_t);
typedef bool (*LNDI_recv_ptz_store_preset_fn)(LNDI_recv_instance_t, int);
typedef bool (*LNDI_recv_ptz_recall_preset_fn)(LNDI_recv_instance_t, int, float);
typedef bool (*LNDI_recv_ptz_simple_fn)(LNDI_recv_instance_t);
typedef bool (*LNDI_recv_ptz_white_balance_manual_fn)(LNDI_recv_instance_t, float, float);
typedef bool (*LNDI_recv_ptz_exposure_manual_fn)(LNDI_recv_instance_t, float);
