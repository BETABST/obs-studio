#pragma once

#import <IOSurface/IOSurface.h>
#include <obs.h>

struct mac_iosurface_copy {
    gs_texture_t *texture;
    gs_texture_t *bridge_texture;
    gs_texrender_t *gl_target;
    enum gs_color_format gl_format;
    IOSurfaceRef in_flight_surface;
    void *in_flight_fence;
    gs_texture_t *metal_barrier_texture;
    gs_stagesurf_t *metal_barrier;
};

void mac_iosurface_release(IOSurfaceRef surface);
void mac_iosurface_copy_destroy(struct mac_iosurface_copy *copy);

/* Consumes one CF retain and one IOSurface use count, even on failure. */
gs_texture_t *mac_iosurface_copy_take(struct mac_iosurface_copy *copy, IOSurfaceRef surface);
