// Small post-processing passes as compute kernels, and render-pass merging with command-buffer splitting, on the
// command buffers of the game's "Engine Command Queue".
#pragma once
#import <Metal/Metal.h>
#include <stdbool.h>

// Load time (the library's constructor, before the game makes its device objects), as measured in the lab: the
// device-level hooks small passes need, so that every render target and pipeline the game creates is seen: shader ids
// of libraries and render pipelines (shaderid.m) and write usage for small colour targets (newTextureWithDescriptor:).
// Merging needs none. True if they are in (all or nothing); without them passes_install leaves small passes off.
bool passes_install_early(id<MTLDevice> device, bool small_passes, bool merge_passes);

// Main queue, after compute_install: the command-buffer and encoder hooks.
// small_passes: the game's one-draw blur/resample/depth passes with a known pixel shader (p2c_kinds.h) become compute
// dispatches. merge_passes: consecutive render passes on the same attachments that load everything become one pass, and
// a command buffer is split after 64 render passes, then every 65. Both off: nothing is installed. A part whose Metal
// methods are missing stays off as a whole. Call once on the main queue, after compute_install: these hooks wrap its hooks.
void passes_install(id<MTLDevice> device, Class commandBufferClass, bool small_passes, bool merge_passes);

// The textures small passes keep alive through their views, for the log: how many, their views, and the textures' bytes.
void passes_kept(unsigned long *textures, unsigned long *views, unsigned long long *bytes);
