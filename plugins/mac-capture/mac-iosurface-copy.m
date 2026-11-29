#include "mac-iosurface-copy.h"

#define GL_SILENCE_DEPRECATION
#import <OpenGL/gl3.h>
#import <CoreVideo/CVPixelBuffer.h>

extern bool gs_texture_rebind_iosurface(gs_texture_t *texture, void *iosurf);

void mac_iosurface_release(IOSurfaceRef surface)
{
    if (surface) {
        IOSurfaceDecrementUseCount(surface);
        CFRelease(surface);
    }
}

bool mac_iosurface_copy_ready(struct mac_iosurface_copy *copy)
{
    if (!copy->in_flight_fence)
        return true;

    GLsync fence = copy->in_flight_fence;
    GLenum status = glClientWaitSync(fence, 0, 0);
    if (status == GL_TIMEOUT_EXPIRED)
        return false;
    if (status == GL_WAIT_FAILED)
        glFinish();

    glDeleteSync(fence);
    mac_iosurface_release(copy->in_flight_surface);
    copy->in_flight_fence = NULL;
    copy->in_flight_surface = NULL;
    return true;
}

bool mac_iosurface_copy_prepare(struct mac_iosurface_copy *copy)
{
    if (gs_get_device_type() == GS_DEVICE_OPENGL)
        return true;
    if (!copy->metal_barrier_texture)
        copy->metal_barrier_texture = gs_texture_create(1, 1, GS_BGRA, 1, NULL, 0);
    if (!copy->metal_barrier)
        copy->metal_barrier = gs_stagesurface_create(1, 1, GS_BGRA);
    return copy->metal_barrier_texture && copy->metal_barrier;
}

void mac_iosurface_copy_retire(struct mac_iosurface_copy *copy, IOSurfaceRef surface)
{
    if (!surface)
        return;

    if (gs_get_device_type() == GS_DEVICE_OPENGL) {
        GLsync fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
        if (fence) {
            copy->in_flight_surface = surface;
            copy->in_flight_fence = fence;
            glFlush();
            return;
        }
        glFinish();
    } else {
        gs_flush();
        /* Metal's staging operation waits on the graphics command queue. */
        gs_stage_texture(copy->metal_barrier, copy->metal_barrier_texture);
    }
    mac_iosurface_release(surface);
}

void mac_iosurface_copy_destroy(struct mac_iosurface_copy *copy)
{
    if (!mac_iosurface_copy_ready(copy)) {
        glFinish();
        glDeleteSync(copy->in_flight_fence);
        mac_iosurface_release(copy->in_flight_surface);
    }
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
    bool replace = !copy->gl_target || copy->gl_format != format ||
                   gs_texture_get_width(copy->texture) != width || gs_texture_get_height(copy->texture) != height;
    gs_texrender_t *target = replace ? gs_texrender_create(format, GS_ZS_NONE) : copy->gl_target;
    if (!target)
        return false;

    gs_texrender_reset(target);
    if (!gs_texrender_begin(target, width, height)) {
        if (replace)
            gs_texrender_destroy(target);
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
    gs_texrender_end(target);

    if (replace) {
        gs_texrender_destroy(copy->gl_target);
        copy->gl_target = target;
        copy->gl_format = format;
    }
    copy->texture = gs_texrender_get_texture(target);
    return true;
}

static bool copy_metal(struct mac_iosurface_copy *copy, gs_texture_t *source, uint32_t width, uint32_t height,
                       enum gs_color_format format)
{
    gs_texture_t *destination = copy->texture;
    bool replace = !destination || gs_texture_get_width(destination) != width ||
                   gs_texture_get_height(destination) != height || gs_texture_get_color_format(destination) != format;
    if (replace)
        destination = gs_texture_create(width, height, format, 1, NULL, 0);
    if (!destination)
        return false;
    gs_copy_texture(destination, source);

    if (replace) {
        gs_texture_destroy(copy->texture);
        copy->texture = destination;
    }
    return true;
}

static enum gs_color_format rectangle_copy_format(IOSurfaceRef surface)
{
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
    if (!mac_iosurface_copy_ready(copy) || !surface || !mac_iosurface_copy_prepare(copy)) {
        mac_iosurface_release(surface);
        return copy->texture;
    }

    bool copied = false;
    gs_texture_t *metal_bridge = NULL;
    if (gs_get_device_type() == GS_DEVICE_OPENGL) {
        if (copy->bridge_texture && !gs_texture_rebind_iosurface(copy->bridge_texture, surface)) {
            gs_texture_destroy(copy->bridge_texture);
            copy->bridge_texture = NULL;
        }
        if (!copy->bridge_texture)
            copy->bridge_texture = gs_texture_create_from_iosurface(surface);
        if (copy->bridge_texture) {
            copied = copy_rectangle(copy, copy->bridge_texture, (uint32_t) IOSurfaceGetWidth(surface),
                                    (uint32_t) IOSurfaceGetHeight(surface), rectangle_copy_format(surface));
        }
    } else {
        metal_bridge = gs_texture_create_from_iosurface(surface);
        if (metal_bridge) {
            copied = copy_metal(copy, metal_bridge, gs_texture_get_width(metal_bridge),
                                gs_texture_get_height(metal_bridge), gs_texture_get_color_format(metal_bridge));
        }
    }
    if (copied) {
        ++copy->sequence;
        mac_iosurface_copy_retire(copy, surface);
    } else {
        mac_iosurface_release(surface);
    }
    gs_texture_destroy(metal_bridge);
    return copy->texture;
}
