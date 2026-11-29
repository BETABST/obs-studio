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
#include <util/platform.h>
#include <OpenGL/OpenGL.h>
#include <dispatch/dispatch.h>
#include <stdatomic.h>

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <IOSurface/IOSurface.h>
#import <CoreVideo/CoreVideo.h>

#define PRESENT_BUFFER_COUNT 3

@interface OBSGLPresentFrame : NSObject {
@public
    id<MTLTexture> texture;
    atomic_bool busy;
}
@end

@implementation OBSGLPresentFrame
- (void)dealloc
{
    [texture release];
    [super dealloc];
}
@end

@interface OBSGLPresenter : NSObject {
@public
    NSView *view;
    CAMetalLayer *layer;
    id<MTLCommandQueue> commandQueue;
    dispatch_queue_t queue;
    NSTimer *timer;
    OBSGLPresentFrame *pending;
    bool taskPending;
    bool refreshing;
    bool stopped;
    uint64_t generation;
    uint64_t drawableGeneration;
    CGSize pixelSize;
    atomic_bool visible;
}
- (void)start;
- (void)stop;
- (void)refresh;
- (void)setPixelSize:(CGSize)size;
- (void)enqueue:(OBSGLPresentFrame *)frame;
@end

@implementation OBSGLPresenter
- (void)dealloc
{
    [layer release];
    [commandQueue release];
    dispatch_release(queue);
    [super dealloc];
}

- (void)refresh
{
    CGSize size;
    uint64_t epoch;
    @synchronized (self) {
        if (stopped) {
            return;
        }
        size = pixelSize;
        epoch = generation;
    }

    NSWindow *window = view.window;
    NSRect bounds = view.bounds;
    bool ready = window && layer.superlayer && !window.miniaturized && !view.hiddenOrHasHiddenAncestor &&
                 (window.occlusionState & NSWindowOcclusionStateVisible) && size.width > 0 && size.height > 0;
    if (ready) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.frame = bounds;
        layer.contentsScale = window.backingScaleFactor;
        if (!CGSizeEqualToSize(layer.drawableSize, size)) {
            layer.drawableSize = size;
        }
        [CATransaction commit];
    }

    @synchronized (self) {
        drawableGeneration = ready && generation == epoch ? epoch : 0;
        atomic_store(&visible, drawableGeneration != 0);
    }
}

- (void)start
{
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (self) {
            if (stopped) {
                return;
            }
        }
        view.wantsLayer = YES;
        [view.layer addSublayer:layer];
        timer = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *unused __unused) {
            [self refresh];
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        [self refresh];
    });
}

- (void)stop
{
    @synchronized (self) {
        stopped = true;
        atomic_store(&visible, false);
        if (pending) {
            atomic_store(&pending->busy, false);
            [pending release];
            pending = nil;
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [timer invalidate];
        timer = nil;
        [layer removeFromSuperlayer];
        [view release];
        view = nil;
    });
}

- (void)setPixelSize:(CGSize)size
{
    @synchronized (self) {
        pixelSize = size;
        ++generation;
        atomic_store(&visible, false);
        if (pending) {
            atomic_store(&pending->busy, false);
            [pending release];
            pending = nil;
        }
        if (refreshing) {
            return;
        }
        refreshing = true;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (self) {
            refreshing = false;
        }
        [self refresh];
    });
}

- (void)enqueue:(OBSGLPresentFrame *)frame
{
    @synchronized (self) {
        if (stopped || !atomic_load(&visible)) {
            return;
        }
        if (pending) {
            atomic_store(&pending->busy, false);
            [pending release];
        }
        atomic_store(&frame->busy, true);
        pending = [frame retain];
        if (taskPending) {
            return;
        }
        taskPending = true;
    }

    dispatch_async(queue, ^{
        // nextDrawable may block while the compositor is busy. The OBS graphics thread
        // continues independently and can replace the queued frame until a drawable is available.
        for (;;) {
            @autoreleasepool {
                uint64_t epoch;
                @synchronized (self) {
                    if (!pending || stopped) {
                        taskPending = false;
                        return;
                    }
                    epoch = generation;
                }
                id<CAMetalDrawable> drawable = [layer nextDrawable];
                OBSGLPresentFrame *frameToPresent = nil;
                @synchronized (self) {
                    if (generation != epoch || !pending) {
                        continue;
                    }
                    frameToPresent = pending;
                    pending = nil;
                }

                id<MTLCommandBuffer> buffer = nil;
                if (drawable && drawable.texture.width == frameToPresent->texture.width &&
                    drawable.texture.height == frameToPresent->texture.height) {
                    buffer = [commandQueue commandBuffer];
                    id<MTLBlitCommandEncoder> blit = [buffer blitCommandEncoder];
                    if (blit) {
                        [blit copyFromTexture:frameToPresent->texture sourceSlice:0 sourceLevel:0
                                 sourceOrigin:MTLOriginMake(0, 0, 0)
                                   sourceSize:MTLSizeMake(drawable.texture.width, drawable.texture.height, 1)
                                    toTexture:drawable.texture destinationSlice:0 destinationLevel:0
                            destinationOrigin:MTLOriginMake(0, 0, 0)];
                        [blit endEncoding];
                    } else {
                        buffer = nil;
                    }
                }

                @synchronized (self) {
                    if (buffer && !stopped && drawableGeneration == epoch && generation == epoch) {
                        [buffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
                            if (completed.status == MTLCommandBufferStatusError) {
                                blog(LOG_WARNING, "OpenGL preview presentation failed: %s",
                                     completed.error.localizedDescription.UTF8String ?: "");
                            }
                            atomic_store(&frameToPresent->busy, false);
                        }];
                        [buffer presentDrawable:drawable];
                        [buffer commit];
                    } else {
                        atomic_store(&frameToPresent->busy, false);
                    }
                }
                [frameToPresent release];
            }
        }
    });
}
@end

struct gl_present_slot {
    OBSGLPresentFrame *frame;
    GLuint texture;
    GLuint fbo;
    GLsync fence;
    uint64_t sequence;
};

struct gl_windowinfo {
    OBSGLPresenter *presenter;
    gs_texture_t *texture;
    GLuint source_fbo;
    struct gl_present_slot slots[PRESENT_BUFFER_COUNT];
    uint64_t sequence;
    uint64_t published_sequence;
    uint64_t retry_after;
};

struct gl_platform {
    NSOpenGLContext *context;
    id<MTLCommandQueue> present_queue;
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
    id<MTLDevice> metalDevice = MTLCreateSystemDefaultDevice();
    platform->present_queue = [metalDevice newCommandQueue];
    [metalDevice release];
    return platform;
}

void gl_platform_destroy(struct gl_platform *platform)
{
    if (!platform)
        return;

    [platform->present_queue release];
    [platform->context release];
    platform->context = nil;

    bfree(platform);
}

static void deletePresentBuffers(gs_texture_t *texture, GLuint fbo, struct gl_present_slot *slots)
{
    if (fbo) {
        gl_delete_framebuffers(1, &fbo);
    }
    if (texture) {
        gs_texture_destroy(texture);
    }
    for (size_t i = 0; i < PRESENT_BUFFER_COUNT; ++i) {
        struct gl_present_slot *slot = &slots[i];
        if (slot->fence) {
            glDeleteSync(slot->fence);
        }
        if (slot->fbo) {
            gl_delete_framebuffers(1, &slot->fbo);
        }
        if (slot->texture) {
            gl_delete_textures(1, &slot->texture);
        }
        [slot->frame release];
    }
}

static IOSurfaceRef createPresentSurface(uint32_t width, uint32_t height)
{
    return IOSurfaceCreate((CFDictionaryRef) @{
        (id) kIOSurfaceWidth: @(width),
        (id) kIOSurfaceHeight: @(height),
        (id) kIOSurfaceBytesPerElement: @4,
        (id) kIOSurfacePixelFormat: @(kCVPixelFormatType_32BGRA),
    });
}

static bool createPresentSlot(struct gl_present_slot *slot, id<MTLDevice> metal, uint32_t width, uint32_t height)
{
    IOSurfaceRef surface = createPresentSurface(width, height);
    if (!surface) {
        return false;
    }

    slot->frame = [[OBSGLPresentFrame alloc] init];
    atomic_init(&slot->frame->busy, false);
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                         width:width
                                                                                        height:height
                                                                                     mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    slot->frame->texture = [metal newTextureWithDescriptor:descriptor iosurface:surface plane:0];
    bool ready = slot->frame->texture && gl_gen_textures(1, &slot->texture) && gl_gen_framebuffers(1, &slot->fbo);
    if (ready) {
        CGLContextObj context = [[NSOpenGLContext currentContext] CGLContextObj];
        glBindTexture(GL_TEXTURE_RECTANGLE_ARB, slot->texture);
        ready = CGLTexImageIOSurface2D(context, GL_TEXTURE_RECTANGLE_ARB, GL_RGBA8, width, height, GL_BGRA,
                                      GL_UNSIGNED_INT_8_8_8_8_REV, surface, 0) == kCGLNoError;
        glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_MAX_LEVEL, 0);
        if (ready) {
            glBindFramebuffer(GL_FRAMEBUFFER, slot->fbo);
            glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE_ARB, slot->texture, 0);
            ready = glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
        }
    }
    CFRelease(surface);
    return ready;
}

static bool updateSwapchainFramebuffer(gs_swapchain_t *swap)
{
    struct gl_windowinfo *info = swap->wi;
    const uint32_t width = swap->info.cx;
    const uint32_t height = swap->info.cy;
    if (!width || !height) {
        return false;
    }
    if (info->texture && gs_texture_get_width(info->texture) == width && gs_texture_get_height(info->texture) == height) {
        return true;
    }

    GLint prev_read_fbo = 0;
    GLint prev_draw_fbo = 0;
    GLint prev_rect = 0;
    GLint prev_2d = 0;
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &prev_read_fbo);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &prev_draw_fbo);
    glGetIntegerv(GL_TEXTURE_BINDING_RECTANGLE, &prev_rect);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &prev_2d);

    struct gl_present_slot slots[PRESENT_BUFFER_COUNT] = {0};
    GLuint source_fbo = 0;
    gs_texture_t *texture = device_texture_create(swap->device, width, height, swap->info.format, 1, NULL,
                                                  GS_RENDER_TARGET);
    bool ready = texture && gl_gen_framebuffers(1, &source_fbo);
    if (ready) {
        glBindFramebuffer(GL_FRAMEBUFFER, source_fbo);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture->texture, 0);
        ready = glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
    }
    for (size_t i = 0; ready && i < PRESENT_BUFFER_COUNT; ++i) {
        ready = createPresentSlot(&slots[i], info->presenter->commandQueue.device, width, height);
    }

    glBindFramebuffer(GL_READ_FRAMEBUFFER, prev_read_fbo);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, prev_draw_fbo);
    glBindTexture(GL_TEXTURE_RECTANGLE_ARB, prev_rect);
    glBindTexture(GL_TEXTURE_2D, prev_2d);

    if (!ready) {
        deletePresentBuffers(texture, source_fbo, slots);
        info->retry_after = os_gettime_ns() + 250000000;
        blog(LOG_WARNING, "Unable to allocate IOSurface-backed preview framebuffers");
        return false;
    }

    [info->presenter setPixelSize:CGSizeMake(width, height)];
    if (swap->device->cur_swap == swap) {
        device_set_render_target(swap->device, texture, NULL);
    }
    deletePresentBuffers(info->texture, info->source_fbo, info->slots);
    info->texture = texture;
    info->source_fbo = source_fbo;
    memcpy(info->slots, slots, sizeof(slots));
    info->retry_after = 0;
    return true;
}

bool gl_platform_init_swapchain(struct gs_swap_chain *swap)
{
    id<MTLCommandQueue> queue = swap->device->plat->present_queue;
    if (!queue) {
        return false;
    }

    OBSGLPresenter *presenter = swap->wi->presenter;
    presenter->commandQueue = [queue retain];
    presenter->layer = [[CAMetalLayer alloc] init];
    presenter->layer.device = queue.device;
    presenter->layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    presenter->layer.framebufferOnly = NO;
    presenter->layer.opaque = YES;
    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    presenter->layer.colorspace = colorSpace;
    CGColorSpaceRelease(colorSpace);

    if (!updateSwapchainFramebuffer(swap)) {
        return false;
    }
    [presenter start];
    return true;
}

void gl_platform_cleanup_swapchain(struct gs_swap_chain *swap)
{
    struct gl_windowinfo *info = swap->wi;
    if (!info) {
        return;
    }
    [info->presenter stop];
    if (info->texture && swap->device->cur_render_target == info->texture) {
        device_set_render_target(swap->device, NULL, NULL);
    }
    deletePresentBuffers(info->texture, info->source_fbo, info->slots);
}

struct gl_windowinfo *gl_windowinfo_create(const struct gs_init_data *info)
{
    if (!info || !info->window.view) {
        return NULL;
    }

    struct gl_windowinfo *windowInfo = bzalloc(sizeof(struct gl_windowinfo));
    OBSGLPresenter *presenter = [[OBSGLPresenter alloc] init];
    presenter->view = [(NSView *) info->window.view retain];
    dispatch_queue_attr_t attributes =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    presenter->queue = dispatch_queue_create("org.obsproject.opengl.present", attributes);
    atomic_init(&presenter->visible, false);
    windowInfo->presenter = presenter;
    return windowInfo;
}

void gl_windowinfo_destroy(struct gl_windowinfo *windowInfo)
{
    if (!windowInfo) {
        return;
    }
    [windowInfo->presenter release];
    bfree(windowInfo);
}

void gl_update(gs_device_t *device)
{
    if (device && device->cur_swap) {
        updateSwapchainFramebuffer(device->cur_swap);
    }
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

static void publishCompletedFrame(struct gl_windowinfo *info)
{
    struct gl_present_slot *latest = NULL;
    for (size_t i = 0; i < PRESENT_BUFFER_COUNT; ++i) {
        struct gl_present_slot *slot = &info->slots[i];
        if (!slot->fence) {
            continue;
        }
        GLenum status = glClientWaitSync(slot->fence, 0, 0);
        if (status == GL_TIMEOUT_EXPIRED) {
            continue;
        }
        if (status == GL_WAIT_FAILED) {
            glFinish();
        }
        glDeleteSync(slot->fence);
        slot->fence = NULL;
        if (!latest || slot->sequence > latest->sequence) {
            latest = slot;
        }
    }
    if (latest && latest->sequence > info->published_sequence) {
        info->published_sequence = latest->sequence;
        [info->presenter enqueue:latest->frame];
    }
}

bool device_is_present_ready(gs_device_t *device)
{
    if (!device || !device->cur_swap) {
        return false;
    }
    gs_swapchain_t *swap = device->cur_swap;
    struct gl_windowinfo *info = swap->wi;
    if (!info) {
        return false;
    }

    if (!info->texture || gs_texture_get_width(info->texture) != swap->info.cx ||
        gs_texture_get_height(info->texture) != swap->info.cy) {
        if (os_gettime_ns() < info->retry_after || !updateSwapchainFramebuffer(swap)) {
            return false;
        }
    }
    publishCompletedFrame(info);
    return atomic_load(&info->presenter->visible);
}

void device_present(gs_device_t *device)
{
    if (!device || !device->cur_swap) {
        return;
    }

    struct gl_windowinfo *info = device->cur_swap->wi;
    if (!info || !info->texture || !atomic_load(&info->presenter->visible)) {
        return;
    }

    publishCompletedFrame(info);
    struct gl_present_slot *slot = NULL;
    for (size_t i = 0; i < PRESENT_BUFFER_COUNT; ++i) {
        struct gl_present_slot *candidate = &info->slots[i];
        if (!candidate->fence && !atomic_load(&candidate->frame->busy)) {
            slot = candidate;
            break;
        }
    }
    if (!slot) {
        return;
    }

    const uint32_t width = gs_texture_get_width(info->texture);
    const uint32_t height = gs_texture_get_height(info->texture);
    GLint prev_read_fbo = 0;
    GLint prev_draw_fbo = 0;
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &prev_read_fbo);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &prev_draw_fbo);
    const bool scissor = glIsEnabled(GL_SCISSOR_TEST);
    const bool srgb = glIsEnabled(GL_FRAMEBUFFER_SRGB);
    glDisable(GL_SCISSOR_TEST);
    glDisable(GL_FRAMEBUFFER_SRGB);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, info->source_fbo);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, slot->fbo);
    glBlitFramebuffer(0, 0, width, height, 0, 0, width, height, GL_COLOR_BUFFER_BIT, GL_NEAREST);
    glBindFramebuffer(GL_READ_FRAMEBUFFER, prev_read_fbo);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, prev_draw_fbo);
    if (scissor) {
        glEnable(GL_SCISSOR_TEST);
    }
    if (srgb) {
        glEnable(GL_FRAMEBUFFER_SRGB);
    }
    slot->sequence = ++info->sequence;
    slot->fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    if (slot->fence) {
        glFlush();
    } else {
        glFinish();
        info->published_sequence = slot->sequence;
        [info->presenter enqueue:slot->frame];
    }
}

bool device_is_monitor_hdr(gs_device_t *device __unused, void *monitor __unused)
{
    return false;
}

void gl_getclientsize(const struct gs_swap_chain *swap, uint32_t *width, uint32_t *height)
{
    if (width)
        *width = gs_texture_get_width(swap->wi->texture);
    if (height)
        *height = gs_texture_get_height(swap->wi->texture);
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
