/******************************************************************************
    Copyright (C) 2013 by Ruwen Hahn <palana@stunned.de>

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 2 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
******************************************************************************/

#include "gl-subsystem.h"
#include <OpenGL/OpenGL.h>
#include <dispatch/dispatch.h>
#include <pthread.h>

#import <Cocoa/Cocoa.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <IOSurface/IOSurface.h>
#import <CoreVideo/CoreVideo.h>

#define PRESENT_BUFFER_COUNT 3

struct gl_windowinfo {
    NSView *view;
    NSOpenGLContext *context;
    gs_texture_t *texture;
    gs_texture_t *textures[PRESENT_BUFFER_COUNT];
    IOSurfaceRef surfaces[PRESENT_BUFFER_COUNT];
    GLuint surface_textures[PRESENT_BUFFER_COUNT];
    GLuint src_fbos[PRESENT_BUFFER_COUNT];
    GLuint dst_fbos[PRESENT_BUFFER_COUNT];
    unsigned int back_index;
    bool shutting_down;
    pthread_mutex_t present_mutex;
    dispatch_queue_t present_queue;
    dispatch_block_t drawable_update;
};

struct gl_platform {
    NSOpenGLContext *context;
};

static NSOpenGLContext *gl_context_create(NSOpenGLContext *share)
{
    NSOpenGLPixelFormatAttribute attributes[] = {NSOpenGLPFADoubleBuffer, NSOpenGLPFAOpenGLProfile,
                                                 NSOpenGLProfileVersion3_2Core, 0};

    NSOpenGLPixelFormat *pixelFormat;
    pixelFormat = [[NSOpenGLPixelFormat alloc] initWithAttributes:attributes];
    if (!pixelFormat) {
        blog(LOG_ERROR, "Failed to create pixel format");
        return nil;
    }

    NSOpenGLContext *context;
    context = [[NSOpenGLContext alloc] initWithFormat:pixelFormat shareContext:share];
    [pixelFormat release];

    if (!context) {
        blog(LOG_ERROR, "Failed to create context");
        return nil;
    }

    [context clearDrawable];

    return context;
}

struct gl_platform *gl_platform_create(gs_device_t *device __unused, uint32_t adapter __unused)
{
    NSOpenGLContext *context = gl_context_create(nil);
    if (!context) {
        blog(LOG_ERROR, "gl_context_create failed");
        return NULL;
    }

    [context makeCurrentContext];
    GLint swapInterval = 0;
    [context setValues:&swapInterval forParameter:NSOpenGLContextParameterSwapInterval];
    const bool isOpenGLLoaded = gladLoadGL() != 0;

    if (!isOpenGLLoaded) {
        blog(LOG_ERROR, "gladLoadGL failed");
        [context release];
        return NULL;
    }

    struct gl_platform *platform = bzalloc(sizeof(struct gl_platform));
    platform->context = context;
    return platform;
}

void gl_platform_destroy(struct gl_platform *platform)
{
    if (!platform)
        return;

    [platform->context release];
    platform->context = nil;

    bfree(platform);
}

static void drain_present_queue(struct gl_windowinfo *info, bool shutdown)
{
    pthread_mutex_lock(&info->present_mutex);
    info->shutting_down = shutdown;
    pthread_mutex_unlock(&info->present_mutex);
}

static void delete_present_buffers(struct gl_windowinfo *info)
{
    if (info->src_fbos[0] || info->src_fbos[1] || info->src_fbos[2]) {
        gl_delete_framebuffers(PRESENT_BUFFER_COUNT, info->src_fbos);
        memset(info->src_fbos, 0, sizeof(info->src_fbos));
    }
    if (info->dst_fbos[0] || info->dst_fbos[1] || info->dst_fbos[2]) {
        gl_delete_framebuffers(PRESENT_BUFFER_COUNT, info->dst_fbos);
        memset(info->dst_fbos, 0, sizeof(info->dst_fbos));
    }
    if (info->surface_textures[0] || info->surface_textures[1] || info->surface_textures[2]) {
        gl_delete_textures(PRESENT_BUFFER_COUNT, info->surface_textures);
        memset(info->surface_textures, 0, sizeof(info->surface_textures));
    }
    for (size_t i = 0; i < PRESENT_BUFFER_COUNT; ++i) {
        gs_texture_destroy(info->textures[i]);
        info->textures[i] = NULL;
        if (info->surfaces[i]) {
            CFRelease(info->surfaces[i]);
            info->surfaces[i] = NULL;
        }
    }
    info->texture = NULL;
}

static void cancel_drawable_update(struct gl_windowinfo *info)
{
    if (info->drawable_update) {
        dispatch_block_cancel(info->drawable_update);
        Block_release(info->drawable_update);
        info->drawable_update = NULL;
    }
}

static IOSurfaceRef create_present_iosurface(uint32_t width, uint32_t height)
{
    NSDictionary *props = @{
        (id) kIOSurfaceWidth: @(width),
        (id) kIOSurfaceHeight: @(height),
        (id) kIOSurfaceBytesPerElement: @(4),
        (id) kIOSurfacePixelFormat: @((uint32_t) kCVPixelFormatType_32BGRA),
    };
    return IOSurfaceCreate((CFDictionaryRef) props);
}

static bool updateSwapchainFramebuffer(gs_swapchain_t *swap)
{
    struct gl_windowinfo *info = swap->wi;
    const uint32_t width = swap->info.cx;
    const uint32_t height = swap->info.cy;
    if (!width || !height)
        return false;

    drain_present_queue(info, false);

    gs_texture_t *textures[PRESENT_BUFFER_COUNT] = {0};
    IOSurfaceRef surfaces[PRESENT_BUFFER_COUNT] = {0};
    GLuint surface_textures[PRESENT_BUFFER_COUNT] = {0};
    GLuint src_fbos[PRESENT_BUFFER_COUNT] = {0};
    GLuint dst_fbos[PRESENT_BUFFER_COUNT] = {0};

    bool ready = gl_gen_textures(PRESENT_BUFFER_COUNT, surface_textures) &&
                 gl_gen_framebuffers(PRESENT_BUFFER_COUNT, src_fbos) &&
                 gl_gen_framebuffers(PRESENT_BUFFER_COUNT, dst_fbos);

    CGLContextObj cgl_ctx = [[NSOpenGLContext currentContext] CGLContextObj];
    for (size_t i = 0; ready && i < PRESENT_BUFFER_COUNT; ++i) {
        textures[i] = device_texture_create(swap->device, width, height, swap->info.format, 1, NULL, GS_RENDER_TARGET);
        surfaces[i] = create_present_iosurface(width, height);
        if (!textures[i] || !surfaces[i]) {
            ready = false;
            break;
        }

        glBindFramebuffer(GL_FRAMEBUFFER, src_fbos[i]);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, textures[i]->texture, 0);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
            ready = false;
            break;
        }

        glBindTexture(GL_TEXTURE_RECTANGLE_ARB, surface_textures[i]);
        CGLError err = CGLTexImageIOSurface2D(cgl_ctx, GL_TEXTURE_RECTANGLE_ARB, GL_RGBA8, width, height, GL_BGRA,
                                              GL_UNSIGNED_INT_8_8_8_8_REV, surfaces[i], 0);
        glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_MAX_LEVEL, 0);
        glBindTexture(GL_TEXTURE_RECTANGLE_ARB, 0);
        if (err != kCGLNoError) {
            ready = false;
            break;
        }

        glBindFramebuffer(GL_FRAMEBUFFER, dst_fbos[i]);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE_ARB, surface_textures[i], 0);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
            ready = false;
            break;
        }
    }
    glBindFramebuffer(GL_FRAMEBUFFER, 0);

    if (!ready) {
        gl_delete_framebuffers(PRESENT_BUFFER_COUNT, src_fbos);
        gl_delete_framebuffers(PRESENT_BUFFER_COUNT, dst_fbos);
        gl_delete_textures(PRESENT_BUFFER_COUNT, surface_textures);
        for (size_t i = 0; i < PRESENT_BUFFER_COUNT; ++i) {
            gs_texture_destroy(textures[i]);
            if (surfaces[i])
                CFRelease(surfaces[i]);
        }
        blog(LOG_ERROR, "Unable to allocate IOSurface-backed preview framebuffers");
        return false;
    }

    if (swap->device->cur_swap == swap)
        device_set_render_target(swap->device, textures[0], NULL);
    delete_present_buffers(info);
    memcpy(info->textures, textures, sizeof(textures));
    memcpy(info->surfaces, surfaces, sizeof(surfaces));
    memcpy(info->surface_textures, surface_textures, sizeof(surface_textures));
    memcpy(info->src_fbos, src_fbos, sizeof(src_fbos));
    memcpy(info->dst_fbos, dst_fbos, sizeof(dst_fbos));
    info->back_index = 0;
    info->texture = textures[0];
    return true;
}

bool gl_platform_init_swapchain(struct gs_swap_chain *swap)
{
    return updateSwapchainFramebuffer(swap);
}

void gl_platform_cleanup_swapchain(struct gs_swap_chain *swap)
{
    struct gl_windowinfo *info = swap->wi;
    if (!info)
        return;

    cancel_drawable_update(info);
    drain_present_queue(info, true);

    if (swap->device->cur_render_target) {
        for (size_t i = 0; i < PRESENT_BUFFER_COUNT; ++i) {
            if (swap->device->cur_render_target == info->textures[i]) {
                device_set_render_target(swap->device, NULL, NULL);
                break;
            }
        }
    }
    delete_present_buffers(info);
}

struct gl_windowinfo *gl_windowinfo_create(const struct gs_init_data *info)
{
    if (!(info && info->window.view)) {
        return NULL;
    }

    NSView *projectorView = info->window.view;

    dispatch_block_t configure_layer = ^{
        projectorView.wantsLayer = YES;
        projectorView.layer.contentsGravity = @"resize";
        projectorView.layer.opaque = YES;
        projectorView.layer.actions = @{@"contents": [NSNull null]};
        if (projectorView.window) {
            projectorView.window.colorSpace = NSColorSpace.sRGBColorSpace;
        }
    };
    if (NSThread.isMainThread)
        configure_layer();
    else
        dispatch_sync(dispatch_get_main_queue(), configure_layer);

    struct gl_windowinfo *windowInfo = bzalloc(sizeof(struct gl_windowinfo));
    if (pthread_mutex_init(&windowInfo->present_mutex, NULL) != 0) {
        bfree(windowInfo);
        return NULL;
    }
    dispatch_queue_attr_t attributes =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    windowInfo->present_queue = dispatch_queue_create("org.obsproject.opengl.present", attributes);
    windowInfo->view = projectorView;
    return windowInfo;
}

void gl_windowinfo_destroy(struct gl_windowinfo *windowInfo)
{
    if (!windowInfo)
        return;

    dispatch_release(windowInfo->present_queue);
    pthread_mutex_destroy(&windowInfo->present_mutex);
    bfree(windowInfo);
}

void gl_update(gs_device_t *device)
{
    if (device && device->cur_swap)
        updateSwapchainFramebuffer(device->cur_swap);
}

void gl_clear_context(gs_device_t *device __unused)
{
    [NSOpenGLContext clearCurrentContext];
}

void device_enter_context(gs_device_t *device)
{
    NSOpenGLContext *platformContext = device->plat->context;
    CGLLockContext(platformContext.CGLContextObj);
    [platformContext makeCurrentContext];
}

void device_leave_context(gs_device_t *device)
{
    glFlush();
    [NSOpenGLContext clearCurrentContext];
    device->cur_vertex_buffer = NULL;
    device->cur_index_buffer = NULL;
    device->cur_render_target = NULL;
    device->cur_zstencil_buffer = NULL;
    device->cur_swap = NULL;
    device->cur_fbo = NULL;

    NSOpenGLContext *platformContext = device->plat->context;
    CGLUnlockContext(platformContext.CGLContextObj);
}

void *device_get_device_obj(gs_device_t *device)
{
    return device->plat->context;
}

void device_load_swapchain(gs_device_t *device, gs_swapchain_t *swap)
{
    if (device->cur_swap == swap)
        return;

    device->cur_swap = swap;
    if (swap) {
        device_set_render_target(device, swap->wi->texture, NULL);
    }
}

bool device_is_present_ready(gs_device_t *device)
{
    if (!device || !device->cur_swap || !device->cur_swap->wi)
        return false;
    // When OBS is in the background (user is playing a 120Hz game in the foreground) or occluded,
    // skip the 60Hz OpenGL preview drawable flush so WindowServer dedicates 100% of its 120Hz
    // composition budget to the active game. Recording and streaming continue at full frame rate.
    if (!NSApp.active)
        return false;
    NSView *view = device->cur_swap->wi->view;
    NSWindow *window = view ? view.window : nil;
    if (window && !(window.occlusionState & NSWindowOcclusionStateVisible))
        return false;
    return true;
}

void device_present(gs_device_t *device)
{
    if (!device || !device->cur_swap)
        return;

    const gs_swapchain_t *swap = device->cur_swap;
    struct gl_windowinfo *info = swap->wi;
    const unsigned int index = info->back_index;
    if (!info->textures[index] || !info->surfaces[index] || !info->src_fbos[index] || !info->dst_fbos[index])
        return;

    const uint32_t width = gs_texture_get_width(info->textures[index]);
    const uint32_t height = gs_texture_get_height(info->textures[index]);

    GLint prev_read_fbo = 0;
    GLint prev_draw_fbo = 0;
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &prev_read_fbo);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &prev_draw_fbo);

    glBindFramebuffer(GL_READ_FRAMEBUFFER, info->src_fbos[index]);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, info->dst_fbos[index]);
    glBlitFramebuffer(0, 0, width, height, 0, height, width, 0, GL_COLOR_BUFFER_BIT, GL_NEAREST);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, prev_read_fbo);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, prev_draw_fbo);
    glFlush();

    IOSurfaceRef surface = info->surfaces[index];
    CFRetain(surface);
    NSView *view = [info->view retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        view.layer.contents = (id) surface;
        [view release];
        CFRelease(surface);
    });

    const unsigned int next_back = (index + 1u) % PRESENT_BUFFER_COUNT;
    info->back_index = next_back;
    info->texture = info->textures[next_back];
    device_set_render_target(device, info->texture, NULL);
}

bool device_is_monitor_hdr(gs_device_t *device __unused, void *monitor __unused)
{
    return false;
}

void gl_getclientsize(const struct gs_swap_chain *swap, uint32_t *width, uint32_t *height)
{
    if (width)
        *width = swap->info.cx;
    if (height)
        *height = swap->info.cy;
}

static bool iosurface_formats(OSType format, enum gs_color_format *gs_format, GLenum *color_format,
                              GLenum *internal_format, GLenum *texture_type)
{
    switch (format) {
        case kCVPixelFormatType_ARGB2101010LEPacked:
            *gs_format = GS_R10G10B10A2;
            *color_format = GL_BGRA;
            *texture_type = GL_UNSIGNED_INT_2_10_10_10_REV;
            break;
        // Older Syphon senders report format 0 for their BGRA surfaces.
        case 0:
        case kCVPixelFormatType_32BGRA:
            *gs_format = GS_BGRA;
            *color_format = convert_gs_format(GS_BGRA);
            *texture_type = GL_UNSIGNED_INT_8_8_8_8_REV;
            break;
        case kCVPixelFormatType_64RGBAHalf:
            *gs_format = GS_RGBA16F;
            *color_format = GL_RGBA;
            *internal_format = GL_RGBA_FLOAT16_APPLE;
            *texture_type = GL_HALF_APPLE;
            return true;
        default:
            blog(LOG_ERROR, "Unexpected IOSurface pixel format: %#x", format);
            return false;
    }

    *internal_format = convert_gs_internal_format(*gs_format);
    return true;
}

gs_texture_t *device_texture_create_from_iosurface(gs_device_t *device, void *iosurf)
{
    IOSurfaceRef ref = (IOSurfaceRef) iosurf;
    struct gs_texture_2d *tex = bzalloc(sizeof(struct gs_texture_2d));
    enum gs_color_format gs_format;
    GLenum color_format, internal_format, texture_type;
    if (!iosurface_formats(IOSurfaceGetPixelFormat(ref), &gs_format, &color_format, &internal_format, &texture_type))
        goto fail;

    tex->base.device = device;
    tex->base.type = GS_TEXTURE_2D;
    tex->base.format = gs_format;
    tex->base.levels = 1;
    tex->base.gl_format = color_format;
    tex->base.gl_internal_format = internal_format;
    tex->base.gl_type = texture_type;
    tex->base.gl_target = GL_TEXTURE_RECTANGLE_ARB;
    tex->base.is_dynamic = false;
    tex->base.is_render_target = false;
    tex->base.gen_mipmaps = false;
    tex->width = (uint32_t) IOSurfaceGetWidth(ref);
    tex->height = (uint32_t) IOSurfaceGetHeight(ref);

    if (!gl_gen_textures(1, &tex->base.texture))
        goto fail;

    if (!gl_bind_texture(tex->base.gl_target, tex->base.texture))
        goto fail;

    CGLError err = CGLTexImageIOSurface2D([[NSOpenGLContext currentContext] CGLContextObj], tex->base.gl_target,
                                          tex->base.gl_internal_format, tex->width, tex->height, tex->base.gl_format,
                                          tex->base.gl_type, ref, 0);

    if (err != kCGLNoError) {
        blog(LOG_ERROR,
             "CGLTexImageIOSurface2D: %u, %s"
             " (device_texture_create_from_iosurface)",
             err, CGLErrorString(err));

        gl_success("CGLTexImageIOSurface2D");
        goto fail;
    }

    if (!gl_tex_param_i(tex->base.gl_target, GL_TEXTURE_MAX_LEVEL, 0))
        goto fail;

    if (!gl_bind_texture(tex->base.gl_target, 0))
        goto fail;

    return (gs_texture_t *) tex;

fail:
    gs_texture_destroy((gs_texture_t *) tex);
    blog(LOG_ERROR, "device_texture_create_from_iosurface (GL) failed");
    return NULL;
}

gs_texture_t *device_texture_open_shared(gs_device_t *device, uint32_t handle)
{
    gs_texture_t *texture = NULL;
    IOSurfaceRef ref = IOSurfaceLookupFromMachPort((mach_port_t) handle);
    texture = device_texture_create_from_iosurface(device, ref);
    CFRelease(ref);
    return texture;
}

bool device_shared_texture_available(void)
{
    return true;
}

bool gs_texture_rebind_iosurface(gs_texture_t *texture, void *iosurf)
{
    if (!texture)
        return false;

    if (!iosurf)
        return false;

    struct gs_texture_2d *tex = (struct gs_texture_2d *) texture;
    IOSurfaceRef ref = (IOSurfaceRef) iosurf;

    enum gs_color_format gs_format;
    GLenum color_format, internal_format, texture_type;
    if (!iosurface_formats(IOSurfaceGetPixelFormat(ref), &gs_format, &color_format, &internal_format, &texture_type))
        return false;

    uint32_t width = (uint32_t) IOSurfaceGetWidth(ref);
    uint32_t height = (uint32_t) IOSurfaceGetHeight(ref);

    if (!gl_bind_texture(tex->base.gl_target, tex->base.texture))
        return false;

    CGLError err = CGLTexImageIOSurface2D([[NSOpenGLContext currentContext] CGLContextObj], tex->base.gl_target,
                                          internal_format, width, height, color_format, texture_type, ref, 0);
    bool unbound = gl_bind_texture(tex->base.gl_target, 0);

    if (err != kCGLNoError) {
        blog(LOG_ERROR,
             "CGLTexImageIOSurface2D: %u, %s"
             " (gs_texture_rebind_iosurface)",
             err, CGLErrorString(err));

        gl_success("CGLTexImageIOSurface2D");
        return false;
    }

    if (!unbound)
        return false;

    tex->base.format = gs_format;
    tex->base.gl_format = color_format;
    tex->base.gl_internal_format = internal_format;
    tex->base.gl_type = texture_type;
    tex->width = width;
    tex->height = height;

    return true;
}
