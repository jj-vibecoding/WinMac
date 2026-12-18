#!/bin/sh
# Exercise the bridge allocation path on a real device without opening a window.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
bridge="$root/tools/macos/metal-bridge.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-clamp.XXXXXX")"
trap 'rm -f "$tmp/test.m" "$tmp/test"; rmdir "$tmp"' EXIT
{
    cat <<'OBJC'
#import <Metal/Metal.h>
#include <os/lock.h>
#include <stdio.h>

typedef uint64_t u64;
static id<MTLDevice> device;
static id<MTLResidencySet> residency;
static os_unfair_lock residency_lock = OS_UNFAIR_LOCK_INIT;
static void make_resident(id<MTLAllocation> t) { [residency addAllocation:t]; }
OBJC
    sed -n '/^static id<MTLTexture> mfx_ensure_private_tex(/,/^}/p
            /^static id<MTLComputePipelineState> mfx_temporal_clamp_pipeline(/,/^}/p' "$bridge"
    cat <<'OBJC'
static id<MTLTexture> prepare(id<MTLTexture> color_view, NSMutableArray *cb_retain)
{
OBJC
    # Stop before the compute encoder. Include the actual switch and allocation.
    sed -n '/id<MTLTexture> clamp_color = nil;/,/^ *COMPUTE$/p' "$bridge" | sed '$d' | sed '$d'
    cat <<'OBJC'
    return clamp_color;
}

int main(void)
{
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (!device) return 1;
        residency = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:NULL];
        if (!residency) return 1;
        id<MTLTexture> previous = nil;
        for (unsigned i = 0; i < 10; ++i) {
            @autoreleasepool {
                NSUInteger w = i == 8 ? 256 : 128;
                MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                    width:w height:64 mipmapped:NO];
                id<MTLTexture> input = [device newTextureWithDescriptor:d];
                NSMutableArray *keep = [NSMutableArray new];
                id<MTLTexture> output = prepare(input, keep);
                [residency commit];
                if (!output || output.width != w || output.height != 64 || output.pixelFormat != input.pixelFormat) return 1;
                if (residency.allocationCount != 1 || ![residency containsAllocation:output]) {
                    fprintf(stderr, "pass %u: expected one resident output, got %lu\n", i + 1, (unsigned long)residency.allocationCount);
                    return 1;
                }
                if (previous && previous.width == w && output != previous) return 1;
                if (previous && previous.width != w && ![keep containsObject:previous]) return 1;
                previous = output;
            }
        }
        puts("Temporal clamp reused one resident texture and retained replaced textures across two resizes");
    }
}
OBJC
} > "$tmp/test.m"
clang -fobjc-arc -mmacosx-version-min=15.0 -framework Metal -framework Foundation "$tmp/test.m" -o "$tmp/test"
WINMAC_METALFX_TEMPORAL_CLAMP=1 "$tmp/test"
