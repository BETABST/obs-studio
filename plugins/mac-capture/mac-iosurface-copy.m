#include "mac-iosurface-copy.h"

#define GL_SILENCE_DEPRECATION
#import <OpenGL/gl3.h>
#import <CoreVideo/CVPixelBuffer.h>
#import <dispatch/dispatch.h>

extern bool gs_texture_rebind_iosurface(gs_texture_t *texture, void *iosurf);

void mac_iosurface_release(IOSurfaceRef surface)
{
    if (surface) {
        IOSurfaceDecrementUseCount(surface);
        CFRelease(surface);
    }
}

static void release_in_flight_gl_surface(struct mac_iosurface_copy *copy, bool wait_for_gpu)
{
    if (copy->in_flight_fence) {
        GLsync fence = (GLsync) copy->in_flight_fence;
        if (wait_for_gpu)
            glWaitSync(fence, 0, GL_TIMEOUT_IGNORED);
        glDeleteSync(fence);
        copy->in_flight_fence = NULL;
    }
    if (copy->in_flight_surface) {
        mac_iosurface_release(copy->in_flight_surface);
        copy->in_flight_surface = NULL;
    }
}

void mac_iosurface_copy_destroy(struct mac_iosurface_copy *copy)
{
    release_in_flight_gl_surface(copy, true);
    gs_texture_destroy(copy->bridge_texture);
    if (copy->gl_target)
        gs_texrender_destroy(copy->gl_target);
    else
        gs_texture_destroy(copy->texture);
    gs_texture_destroy(copy->metal_barrier_texture);
    gs_stagesurface_destroy(copy->metal_barrier);
    *copy = (struct mac_iosurface_copy) {0};
}

static bool copy_rectangle(struct mac_iosurface_copy *copy, gs_texture_t *source, uint32_t width, uint32_t height,
                           enum gs_color_format format)
{
    release_in_flight_gl_surface(copy, false);
    if (copy->gl_format != format) {
        gs_texrender_destroy(copy->gl_target);
        copy->gl_target = NULL;
        copy->texture = NULL;
        copy->gl_format = format;
    }
    if (!copy->gl_target)
        copy->gl_target = gs_texrender_create(format, GS_ZS_NONE);
    gs_texrender_reset(copy->gl_target);
    if (!gs_texrender_begin(copy->gl_target, width, height)) {
        copy->texture = gs_texrender_get_texture(copy->gl_target);
        return false;
    }

    bool srgb = gs_framebuffer_srgb_enabled();
    gs_enable_framebuffer_srgb(false);
    gs_ortho(0.0f, (float) width, 0.0f, (float) height, -100.0f, 100.0f);
    gs_blend_state_push();
    gs_blend_function(GS_BLEND_ONE, GS_BLEND_ZERO);
    gs_effect_t *effect = obs_get_base_effect(OBS_EFFECT_DEFAULT_RECT);
    gs_effect_set_texture(gs_effect_get_param_by_name(effect, "image"), source);
    while (gs_effect_loop(effect, "Draw"))
        gs_draw_sprite(source, 0, width, height);
    gs_blend_state_pop();
    gs_enable_framebuffer_srgb(srgb);
    gs_texrender_end(copy->gl_target);

    // Flush the GPU command buffer asynchronously without calling glFinish() (which stalls the CPU
    // and inserts a hard barrier into the Apple GPU pipeline), then release the IOSurface after 800us.
    glFlush();
    copy->texture = gs_texrender_get_texture(copy->gl_target);
    return true;
}

static void copy_metal(struct mac_iosurface_copy *copy, gs_texture_t *source, uint32_t width, uint32_t height,
                       enum gs_color_format format)
{
    if (!copy->metal_barrier_texture)
        copy->metal_barrier_texture = gs_texture_create(1, 1, GS_BGRA, 1, NULL, 0);
    if (!copy->metal_barrier)
        copy->metal_barrier = gs_stagesurface_create(1, 1, GS_BGRA);
    if (!copy->metal_barrier_texture || !copy->metal_barrier)
        return;

    gs_texture_t *destination = copy->texture;
    bool replace = !destination || gs_texture_get_width(destination) != width ||
                   gs_texture_get_height(destination) != height || gs_texture_get_color_format(destination) != format;
    if (replace)
        destination = gs_texture_create(width, height, format, 1, NULL, 0);
    if (!destination)
        return;

    gs_copy_texture(destination, source);
    gs_flush();
    // Metal's staging operation waits on the same command queue. Use one texel as a completion barrier.
    // The captured frame is never staged or mapped to the CPU.
    gs_stage_texture(copy->metal_barrier, copy->metal_barrier_texture);

    if (replace) {
        gs_texture_destroy(copy->texture);
        copy->texture = destination;
    }
}

static enum gs_color_format rectangle_copy_format(IOSurfaceRef surface)
{
    // Cocoa's Rectangle wrapper exposes its GL enum through gs_texture_get_color_format().
    switch (IOSurfaceGetPixelFormat(surface)) {
    case kCVPixelFormatType_64RGBAHalf:
        return GS_RGBA16F;
    case kCVPixelFormatType_ARGB2101010LEPacked:
        return GS_R10G10B10A2;
    default:
        return GS_BGRA;
    }
}

gs_texture_t *mac_iosurface_copy_take(struct mac_iosurface_copy *copy, IOSurfaceRef surface)
{
    if (!surface)
        return copy->texture;

    bool async_release = false;
    if (copy->bridge_texture && !gs_texture_rebind_iosurface(copy->bridge_texture, surface)) {
        gs_texture_destroy(copy->bridge_texture);
        copy->bridge_texture = NULL;
    }
    if (!copy->bridge_texture)
        copy->bridge_texture = gs_texture_create_from_iosurface(surface);

    gs_texture_t *bridge = copy->bridge_texture;
    if (bridge) {
        uint32_t width = gs_texture_get_width(bridge);
        uint32_t height = gs_texture_get_height(bridge);
        if (width && height) {
            if (gs_texture_is_rect(bridge))
                async_release = copy_rectangle(copy, bridge, width, height, rectangle_copy_format(surface));
            else
                copy_metal(copy, bridge, width, height, gs_texture_get_color_format(bridge));
        }
    }
    if (async_release) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 800 * NSEC_PER_USEC),
                       dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
                           mac_iosurface_release(surface);
                       });
    } else {
        mac_iosurface_release(surface);
    }
    return copy->texture;
}
