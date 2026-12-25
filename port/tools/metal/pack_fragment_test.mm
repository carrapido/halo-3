#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <stdio.h>
#include <string.h>
#include <string>

#include "../../sdk/d3d/metal_pack_pipeline.h"

namespace {

constexpr uint32_t k_targets = 2, k_width = 4, k_height = 2;
constexpr uint32_t k_pixel_x = 3, k_pixel_y = 1;

struct Color {
    float r, g, b, a;
};

struct Pixels {
    Color target[k_targets];
};

id<MTLDevice> g_device;
id<MTLCommandQueue> g_queue;
const char *g_test = "";
uint32_t g_checks = 0, g_failures = 0;

bool expect(bool holds, const std::string &what)
{
    g_checks++;
    if (holds)
        return true;
    g_failures++;
    printf("FAIL %s: %s\n", g_test, what.c_str());
    return false;
}

std::string message_of(NSError *error)
{
    return error != nil ? error.localizedDescription.UTF8String : "no error reported";
}

void expect_color(Color actual, Color wanted, const std::string &what)
{
    char text[200];
    snprintf(text, sizeof(text), " is (%g, %g, %g, %g), expected (%g, %g, %g, %g)", actual.r, actual.g, actual.b,
             actual.a, wanted.r, wanted.g, wanted.b, wanted.a);
    expect(memcmp(&actual, &wanted, sizeof(Color)) == 0, what + text);
}

NSString *const k_full_screen = @R"(
#include <metal_stdlib>
using namespace metal;
vertex float4 full_screen(uint index [[vertex_id]])
{
    return float4(float2((index << 1) & 2, index & 2) * 2.0 - 1.0, 0.0, 1.0);
}
)";

NSString *const k_position_fragment = @R"(
#include <metal_stdlib>
using namespace metal;
constant bool alpha_enable [[function_constant(0)]];
struct sample_out
{
    float4 out_var_SV_Target0 [[color(0)]];
    float4 out_var_SV_Target1 [[color(1)]];
};
static float4 doubled(float4 value)
{
    return value * 2.0;
}
fragment sample_out sample(float4 gl_FragCoord [[position]])
{
    sample_out out = {};
    out.out_var_SV_Target0 = float4(gl_FragCoord.xy, alpha_enable ? 1.0 : 3.0, 0.1);
    out.out_var_SV_Target1 = doubled(float4(gl_FragCoord.y, 5.0, 7.0, 0.3));
    return out;
}
)";

NSString *const k_plain_fragment = @R"(
#include <metal_stdlib>
using namespace metal;
struct sample_out
{
    float4 out_var_SV_Target1 [[color(1)]];
};
fragment sample_out sample()
{
    sample_out out = {};
    out.out_var_SV_Target1 = float4(1.0, 2.0, 3.0, 4.0);
    return out;
}
)";

NSString *const k_void_fragment = @R"(
#include <metal_stdlib>
using namespace metal;
fragment void sample()
{
}
)";

s_gpu_graphics_state patched_state(int32_t bias_0, int32_t bias_1, int16_t offset_x, int32_t offset_y)
{
    s_gpu_graphics_state state = {};
    state.color_exp_bias[0] = bias_0;
    state.color_exp_bias[1] = bias_1;
    state.fragcoord_offset[0] = (uint16_t)offset_x;
    state.fragcoord_offset[1] = offset_y;
    return state;
}

id<MTLFunction> make_function(NSString *source, NSString *name, MTLFunctionConstantValues *constants)
{
    NSError *error = nil;
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = MTLLanguageVersion3_0;
    id<MTLLibrary> library = [g_device newLibraryWithSource:source options:options error:&error];
    id<MTLFunction> function = constants != nil
                                   ? [library newFunctionWithName:name constantValues:constants error:&error]
                                   : [library newFunctionWithName:name];
    expect(function != nil, std::string("function ") + name.UTF8String + ": " + message_of(error));
    return function;
}

MTLRenderPassDescriptor *make_pass()
{
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    for (uint32_t i = 0; i < k_targets; i++) {
        MTLTextureDescriptor *descriptor = [MTLTextureDescriptor new];
        descriptor.pixelFormat = MTLPixelFormatRGBA32Float;
        descriptor.width = k_width;
        descriptor.height = k_height;
        descriptor.usage = MTLTextureUsageRenderTarget;
        descriptor.storageMode = MTLStorageModeShared;
        pass.colorAttachments[i].texture = [g_device newTextureWithDescriptor:descriptor];
        pass.colorAttachments[i].loadAction = MTLLoadActionClear;
        pass.colorAttachments[i].storeAction = MTLStoreActionStore;
    }
    return pass;
}

Pixels render(NSString *fragment_source, const s_gpu_graphics_state &state)
{
    Pixels pixels = {};
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = make_function(k_full_screen, @"full_screen", nil);
    descriptor.fragmentFunction =
        make_function(fragment_source, @"sample", metal_pack_constant_values(metal_pack_fragment_constants(state)));
    for (uint32_t i = 0; i < k_targets; i++)
        descriptor.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA32Float;
    NSError *error = nil;
    id<MTLRenderPipelineState> pipeline = [g_device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (!expect(pipeline != nil, "pipeline: " + message_of(error)))
        return pixels;
    MTLRenderPassDescriptor *pass = make_pass();
    id<MTLCommandBuffer> commands = [g_queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    for (uint32_t i = 0; i < k_targets; i++)
        [pass.colorAttachments[i].texture getBytes:&pixels.target[i] bytesPerRow:k_width * sizeof(Color)
                                        fromRegion:MTLRegionMake2D(k_pixel_x, k_pixel_y, 1, 1) mipmapLevel:0];
    return pixels;
}

NSString *patched(NSString *source)
{
    NSString *result = metal_pack_fragment_source(source, @"sample");
    expect(result != nil, "the source is patched");
    return result;
}

void test_scaled_outputs()
{
    NSString *source = patched(k_position_fragment);
    if (source == nil)
        return;
    const Pixels pixels = render(source, patched_state(3, -1, 0, 0));
    expect_color(pixels.target[0], {28, 12, 24, 0.1f * 8}, "output 0, scaled by 8");
    expect_color(pixels.target[1], {1.5f, 5, 7, 0.3f}, "output 1, scaled by 0.5");
}

void test_scale_follows_the_attachment()
{
    NSString *source = patched(k_plain_fragment);
    if (source == nil)
        return;
    const Pixels pixels = render(source, patched_state(3, 1, 0, 0));
    expect_color(pixels.target[1], {2, 4, 6, 8}, "attachment 1, scaled by its own bias");
}

void test_offset_fragment_coordinate()
{
    NSString *source = patched(k_position_fragment);
    if (source == nil)
        return;
    const Pixels pixels = render(source, patched_state(0, 0, -5, 9));
    expect_color(pixels.target[0], {-1.5f, 10.5f, 3, 0.1f}, "the coordinate (3.5, 1.5) offset by (-5, 9)");
    expect_color(pixels.target[1], {21, 10, 14, 0.6f}, "the offset coordinate in output 1");
}

void test_identity()
{
    NSString *source = patched(k_position_fragment);
    if (source == nil)
        return;
    const Pixels wanted = render(k_position_fragment, {}), actual = render(source, {});
    for (uint32_t i = 0; i < k_targets; i++)
        expect_color(actual.target[i], wanted.target[i], "output " + std::to_string(i));
}

bool declares(NSString *source, uint32_t constant)
{
    return [source containsString:[NSString stringWithFormat:@"[[function_constant(%u)]]", constant]];
}

void test_only_used_constants_are_declared()
{
    NSString *position = patched(k_position_fragment), *plain = patched(k_plain_fragment);
    expect(declares(position, 32304) && declares(position, 32305), "a scale for each output");
    expect(!declares(position, 32306) && !declares(position, 32307), "no scale without an output");
    expect(declares(position, 32308) && declares(position, 32309), "the offset of a used coordinate");
    expect(!declares(plain, 32304) && declares(plain, 32305), "the scale of attachment 1 alone");
    expect(!declares(plain, 32308) && !declares(plain, 32309), "no offset without a coordinate");
    expect([patched(k_void_fragment) isEqualToString:k_void_fragment], "nothing to patch, nothing changed");
}

NSString *replacing(NSString *source, NSString *text, NSString *replacement)
{
    expect([source containsString:text], std::string("the sample holds ") + text.UTF8String);
    return [source stringByReplacingOccurrencesOfString:text withString:replacement];
}

void expect_refused(NSString *source, const std::string &what)
{
    expect(metal_pack_fragment_source(source, @"sample") == nil, what + " is refused");
}

void test_unexpected_shapes_are_refused()
{
    NSString *source = k_position_fragment, *result = @"    return out;";
    expect_refused(replacing(source, result, @"    if (alpha_enable)\n        return out;\n    return out;"),
                   "a second return");
    expect_refused(replacing(source, result, @"    return { float4(1.0), float4(2.0) };"),
                   "a return of something else");
    expect_refused(replacing(source, result, @"    out.out_var_SV_Target1 = float4(0.0);\n    return out;"),
                   "an output written twice");
    expect_refused(replacing(source, @"out.out_var_SV_Target1 = ", @"out.out_var_SV_Target1.xyzw = "),
                   "an output written by component");
    expect_refused(replacing(source, @"float4 out_var_SV_Target1 ", @"uint4 out_var_SV_Target1 "), "an integer output");
    expect_refused(replacing(source, @"[[color(1)]]", @"[[color(4)]]"), "an output past the last attachment");
    expect_refused(replacing(source, @"[[position]]", @"[[position, center_no_perspective]]"),
                   "another coordinate parameter");
    expect_refused(replacing(source, @"fragment sample_out sample(", @"fragment sample_out other("),
                   "another entry point");
    expect_refused(@"", "an empty source");
}

NSString *base_name(NSString *path) { return path.lastPathComponent.stringByDeletingPathExtension; }

void check_pack_source(NSString *path)
{
    NSString *source = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    NSString *name = [@"h3_module_" stringByAppendingString:base_name(path)];
    if (![source containsString:[NSString stringWithFormat:@" %@(", name]] || ![source containsString:@"\nfragment "])
        return;
    NSString *result = metal_pack_fragment_source(source, name);
    if (!expect(result != nil, std::string(name.UTF8String) + " is patched") || !metal_pack_module_is_drawable(source))
        return;
    const uint32_t outputs = metal_stage_interface(source, [name stringByAppendingString:@"_out"]).color_outputs;
    for (uint32_t i = 0; i < GPU_MAX_COLOR_ATTACHMENTS; i++)
        expect(declares(result, 32304 + i) == ((outputs & (1u << i)) != 0), std::string(name.UTF8String) + ": scales");
    expect(declares(result, 32308) == [source containsString:@"gl_FragCoord"],
           std::string(name.UTF8String) + ": offset");
    make_function(result, name, metal_pack_constant_values(metal_pack_fragment_constants(patched_state(3, -1, -5, 9))));
}

void check_pack_sources(NSString *directory)
{
    g_test = "pack sources";
    uint32_t files = 0;
    for (NSString *file in [NSFileManager.defaultManager contentsOfDirectoryAtPath:directory error:nil])
        @autoreleasepool {
            if (![file.pathExtension isEqualToString:@"metal"])
                continue;
            files++;
            check_pack_source([directory stringByAppendingPathComponent:file]);
        }
    expect(files != 0, "the directory holds .metal modules");
    printf("%u pack sources read\n", files);
}

struct Test {
    const char *name;
    void (*run)();
};

constexpr Test k_tests[] = {
    {"scaled outputs", test_scaled_outputs},
    {"scale follows the attachment", test_scale_follows_the_attachment},
    {"offset fragment coordinate", test_offset_fragment_coordinate},
    {"identity", test_identity},
    {"only used constants are declared", test_only_used_constants_are_declared},
    {"unexpected shapes are refused", test_unexpected_shapes_are_refused},
};

}

int main(int argc, char **argv)
{
    @autoreleasepool {
        g_device = MTLCreateSystemDefaultDevice();
        g_queue = [g_device newCommandQueue];
        for (const Test &test : k_tests) {
            g_test = test.name;
            const uint32_t before = g_failures;
            test.run();
            printf("%s %s\n", g_failures != before ? "FAILED" : "passed", test.name);
        }
        if (argc > 1)
            check_pack_sources(@(argv[1]));
        printf("%u checks, %u failures\n", g_checks, g_failures);
        return g_failures == 0 ? 0 : 1;
    }
}
