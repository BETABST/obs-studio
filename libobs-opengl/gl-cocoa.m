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

struct gl_windowinfo {
    NSView *view;
    NSOpenGLContext *context;
    gs_texture_t *texture;
    gs_texture_t *textures[2];
    GLuint fbos[2];
    unsigned int back_index;
    int reading_index;
    GLsync pending_fence;
    GLsync read_fences[2];
    uint32_t pending_width;
    uint32_t pending_height;
    bool present_scheduled;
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
    GLsync pending = info->pending_fence;
    info->pending_fence = NULL;
    pthread_mutex_unlock(&info->present_mutex);
    if (pending)
        glDeleteSync(pending);
    dispatch_sync(info->present_queue, ^{});
}

static void delete_present_buffers(struct gl_windowinfo *info)
{
    for (size_t i = 0; i < 2; ++i) {
        if (info->read_fences[i]) {
            glWaitSync(info->read_fences[i], 0, GL_TIMEOUT_IGNORED);
            glDeleteSync(info->read_fences[i]);
            info->read_fences[i] = NULL;
        }
        gs_texture_destroy(info->textures[i]);
        info->textures[i] = NULL;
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

static void request_drawable_update(struct gl_windowinfo *info)
{
    cancel_drawable_update(info);
    NSOpenGLContext *context = info->context;
    // AppKit requires drawable geometry updates on the main thread when the context has a view.
    // Capture only the context so the task never dereferences an OBS swapchain after it is destroyed.
    dispatch_block_t update = ^{
        CGLContextObj context_obj = context.CGLContextObj;
        CGLLockContext(context_obj);
        [context update];
        CGLUnlockContext(context_obj);
    };
    if (NSThread.isMainThread) {
        update();
    } else {
        info->drawable_update = dispatch_block_create(0, update);
        dispatch_async(dispatch_get_main_queue(), info->drawable_update);
    }
}

static bool updateSwapchainFramebuffer(gs_swapchain_t *swap)
{
    struct gl_windowinfo *info = swap->wi;
    const uint32_t width = swap->info.cx;
    const uint32_t height = swap->info.cy;
    if (!width || !height)
        return false;

    drain_present_queue(info, false);

    gs_texture_t *textures[2] = {0};
    GLuint fbos[2] = {0};
    for (size_t i = 0; i < 2; ++i) {
        textures[i] = device_texture_create(swap->device, width, height, swap->info.format, 1, NULL, GS_RENDER_TARGET);
        if (!textures[i]) {
            gs_texture_destroy(textures[0]);
            gs_texture_destroy(textures[1]);
            blog(LOG_ERROR, "Unable to allocate OpenGL preview backing textures");
            return false;
        }
    }
    glFlush();

    NSOpenGLContext *context = info->context;
    CGLContextObj context_obj = context.CGLContextObj;
    CGLLockContext(context_obj);
    [context makeCurrentContext];

    bool ready = gl_gen_framebuffers(2, fbos);
    for (size_t i = 0; ready && i < 2; ++i) {
        glBindFramebuffer(GL_FRAMEBUFFER, fbos[i]);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, textures[i]->texture, 0);
        ready = glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
    }
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    if (ready)
        gl_delete_framebuffers(2, info->fbos);
    else
        gl_delete_framebuffers(2, fbos);
    glFlush();
    [swap->device->plat->context makeCurrentContext];
    CGLUnlockContext(context_obj);

    if (!ready) {
        gs_texture_destroy(textures[0]);
        gs_texture_destroy(textures[1]);
        blog(LOG_ERROR, "Unable to attach OpenGL preview framebuffers");
        return false;
    }

    if (swap->device->cur_swap == swap)
        device_set_render_target(swap->device, textures[0], NULL);
    delete_present_buffers(info);
    memcpy(info->fbos, fbos, sizeof(fbos));
    memcpy(info->textures, textures, sizeof(textures));
    info->back_index = 0;
    info->texture = textures[0];
    request_drawable_update(info);
    return true;
}

bool gl_platform_init_swapchain(struct gs_swap_chain *swap)
{
    struct gl_windowinfo *info = swap->wi;
    NSOpenGLContext *context = gl_context_create(swap->device->plat->context);
    if (!context)
        return false;

    info->context = context;
    CGLContextObj context_obj = context.CGLContextObj;
    CGLLockContext(context_obj);
#pragma clang diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
    [context setView:info->view];
#pragma clang diagnostic pop
    GLint swap_interval = 0;
    [context setValues:&swap_interval forParameter:NSOpenGLContextParameterSwapInterval];
    CGLUnlockContext(context_obj);

    return updateSwapchainFramebuffer(swap);
}

void gl_platform_cleanup_swapchain(struct gs_swap_chain *swap)
{
    struct gl_windowinfo *info = swap->wi;
    if (!info || !info->context)
        return;

    cancel_drawable_update(info);
    drain_present_queue(info, true);
    NSOpenGLContext *context = info->context;
    CGLContextObj context_obj = context.CGLContextObj;
    CGLLockContext(context_obj);
    [context makeCurrentContext];
    gl_delete_framebuffers(2, info->fbos);
    glFlush();
    if (NSThread.isMainThread)
        [context clearDrawable];
    [swap->device->plat->context makeCurrentContext];
    CGLUnlockContext(context_obj);

    if (swap->device->cur_render_target &&
        (swap->device->cur_render_target == info->textures[0] || swap->device->cur_render_target == info->textures[1]))
        device_set_render_target(swap->device, NULL, NULL);
    delete_present_buffers(info);
    [context release];
    info->context = nil;
}

struct gl_windowinfo *gl_windowinfo_create(const struct gs_init_data *info)
{
    if (!(info && info->window.view)) {
        return NULL;
    }

    NSView *projectorView = info->window.view;

#pragma clang diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
    projectorView.wantsBestResolutionOpenGLSurface = YES;
#pragma clang diagnostic pop

    if (projectorView.window) {
        projectorView.window.colorSpace = NSColorSpace.sRGBColorSpace;
    }

    struct gl_windowinfo *windowInfo = bzalloc(sizeof(struct gl_windowinfo));
    if (pthread_mutex_init(&windowInfo->present_mutex, NULL) != 0) {
        bfree(windowInfo);
        return NULL;
    }
    dispatch_queue_attr_t attributes =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    windowInfo->present_queue = dispatch_queue_create("org.obsproject.opengl.present", attributes);
    windowInfo->reading_index = -1;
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

static void present_queued_frames(struct gl_windowinfo *info)
{
    NSOpenGLContext *context = info->context;
    CGLContextObj context_obj = context.CGLContextObj;
    for (;;) {
        pthread_mutex_lock(&info->present_mutex);
        GLsync pending = info->pending_fence;
        if (!pending || info->shutting_down) {
            info->present_scheduled = false;
            pthread_mutex_unlock(&info->present_mutex);
            return;
        }
        unsigned int index = info->back_index ^ 1u;
        const uint32_t width = info->pending_width;
        const uint32_t height = info->pending_height;
        info->pending_fence = NULL;
        info->reading_index = (int) index;
        pthread_mutex_unlock(&info->present_mutex);

        @autoreleasepool {
            CGLLockContext(context_obj);
            [context makeCurrentContext];
            glWaitSync(pending, 0, GL_TIMEOUT_IGNORED);
            glDeleteSync(pending);
            glBindFramebuffer(GL_READ_FRAMEBUFFER, info->fbos[index]);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, 0);
            glBlitFramebuffer(0, 0, gs_texture_get_width(info->textures[index]),
                              gs_texture_get_height(info->textures[index]), 0, height, width, 0, GL_COLOR_BUFFER_BIT,
                              GL_NEAREST);
            bool blitted = gl_success("glBlitFramebuffer");

            // The presentation context has finished submitting reads from this slot. Publish a GPU fence before
            // releasing the slot so rendering can reuse it while flushBuffer waits for the drawable.
            GLsync read_fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
            if (read_fence)
                glFlush();
            else
                glFinish();

            pthread_mutex_lock(&info->present_mutex);
            info->read_fences[index] = read_fence;
            info->reading_index = -1;
            pthread_mutex_unlock(&info->present_mutex);

            if (blitted)
                [context flushBuffer];
            [NSOpenGLContext clearCurrentContext];
            CGLUnlockContext(context_obj);
        }
    }
}

void device_present(gs_device_t *device)
{
    if (!device || !device->cur_swap)
        return;

    const gs_swapchain_t *swap = device->cur_swap;
    struct gl_windowinfo *info = swap->wi;
    const unsigned int next_back = info->back_index ^ 1u;
    pthread_mutex_lock(&info->present_mutex);
    bool slot_busy = info->reading_index == (int) next_back;
    pthread_mutex_unlock(&info->present_mutex);
    if (slot_busy)
        return;

    GLsync fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    if (!fence)
        return;
    glFlush();

    pthread_mutex_lock(&info->present_mutex);
    if (info->reading_index == (int) next_back) {
        // The queue took the older frame while we were submitting this one. Keep rendering in the current slot.
        pthread_mutex_unlock(&info->present_mutex);
        glDeleteSync(fence);
        return;
    }

    GLsync superseded = info->pending_fence;
    GLsync read_fence = info->read_fences[next_back];
    info->read_fences[next_back] = NULL;
    info->pending_fence = fence;
    info->pending_width = swap->info.cx;
    info->pending_height = swap->info.cy;
    info->back_index = next_back;
    info->texture = info->textures[next_back];
    bool schedule = !info->present_scheduled;
    info->present_scheduled = true;
    pthread_mutex_unlock(&info->present_mutex);

    if (superseded)
        glDeleteSync(superseded);
    if (read_fence) {
        glWaitSync(read_fence, 0, GL_TIMEOUT_IGNORED);
        glDeleteSync(read_fence);
    }
    device_set_render_target(device, info->texture, NULL);

    if (schedule)
        dispatch_async(info->present_queue, ^{ present_queued_frames(info); });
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
