#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <string>

#include "../../sdk/d3d/metal_pack_pipeline.h"
#include "pack_test_support.h"

namespace {

constexpr uint32_t k_targets = 2, k_width = 4, k_height = 2;
constexpr uint32_t k_pixel_x = 3, k_pixel_y = 1;

struct Pixels {
    Color target[k_targets];
};

void expect_color(Color actual, Color wanted, const std::string &what)
{
    char text[200];
    snprintf(text, sizeof(text), " is (%g, %g, %g, %g), expected (%g, %g, %g, %g)", actual.r, actual.g, actual.b,
             actual.a, wanted.r, wanted.g, wanted.b, wanted.a);
    expect(memcmp(&actual, &wanted, sizeof(Color)) == 0, what + text);
}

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

NSString *const k_power_fragment = @R"(
#include <metal_stdlib>
using namespace metal;
struct sample_out
{
    float4 out_var_SV_Target0 [[color(0)]];
    float4 out_var_SV_Target1 [[color(1)]];
};
static float3 my_powr(float3 value)
{
    return value + 1.0;
}
fragment sample_out sample(float4 gl_FragCoord [[position]])
{
    sample_out out = {};
    float3 base = float3(0.25, 0.5, 0.75) * (gl_FragCoord.x / 4.0);
    out.out_var_SV_Target0 = float4(powr(base, float3(2.2, 0.45, 8.0)), powr(gl_FragCoord.y / 2.0, 3.0));
    out.out_var_SV_Target1 = float4(my_powr(base), fast::powr(base.x, 2.0));
    return out;
}
)";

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

const MetalPowerFunction &power_named(const char *name)
{
    static const MetalPowerFunction k_missing = {"missing", nullptr, nullptr};
    const MetalPowerFunction *power = metal_power_function(name);
    expect(power != nullptr, std::string(name) + " is a power function");
    return power != nullptr ? *power : k_missing;
}

NSUInteger count_of(NSString *source, NSString *pattern)
{
    NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    return [expression numberOfMatchesInString:source options:0 range:NSMakeRange(0, source.length)];
}

void test_power_function_names()
{
    expect(strcmp(power_named("precise").name, "precise") == 0, "precise is named");
    expect(metal_power_function(nullptr) == &power_named("exp2"), "no name means exp2");
    expect(metal_power_function("") == &power_named("exp2"), "an empty name means exp2");
    expect(power_named("precise").call == nullptr, "precise can still be asked for");
    expect(metal_power_function("exp2") != metal_power_function("fast"), "exp2 and fast differ");
    expect(metal_power_function("quick") == nullptr, "an unknown name is no power function");
}

void test_precise_power_keeps_the_source()
{
    expect(metal_pack_source_with_power(k_power_fragment, power_named("precise")) == k_power_fragment,
           "precise returns the source itself");
    for (const char *name : {"exp2", "fast"})
        expect([metal_pack_source_with_power(k_plain_fragment, power_named(name)) isEqualToString:k_plain_fragment],
               std::string(name) + " leaves a source without powr as it is");
}

void test_a_power_definition_without_its_place_gives_no_source()
{
    NSString *metal_namespace = @"using namespace metal;\n";
    NSString *without_place = [k_power_fragment stringByReplacingOccurrencesOfString:metal_namespace withString:@""];
    if (!expect(![without_place isEqualToString:k_power_fragment], "the source opens the metal namespace"))
        return;
    expect(metal_pack_source_with_power(without_place, power_named("exp2")) == nil,
           "exp2 gives no source when its definition has no place");
    expect(metal_pack_source_with_power(without_place, power_named("fast")) != nil,
           "fast, which defines nothing, still gives a source");
}

void test_power_calls_are_rewritten()
{
    NSString *const bare_call = @"(?<![:\\w])powr\\(";
    expect(count_of(k_power_fragment, bare_call) == 2, "the source calls powr twice");
    NSString *as_exp2 = metal_pack_source_with_power(k_power_fragment, power_named("exp2"));
    expect(count_of(as_exp2, bare_call) == 0, "exp2 leaves no call of powr");
    expect(count_of(as_exp2, @"(?<!T )h3_powr\\(") == 2, "exp2 calls its own function twice");
    expect(count_of(as_exp2, @"T h3_powr\\(T x, T y\\)") == 1, "exp2 defines its function once");
    expect(count_of(as_exp2, @"exp2\\(y \\* log2\\(x\\)\\)") == 1, "as exp2 of y times log2 of x");
    NSString *as_fast = metal_pack_source_with_power(k_power_fragment, power_named("fast"));
    expect(count_of(as_fast, bare_call) == 0, "fast leaves no call of powr");
    expect(count_of(as_fast, @"(?<!:)fast::powr\\(") == 3, "fast qualifies both calls and keeps the third");
    for (NSString *source in @[as_exp2, as_fast]) {
        expect(count_of(source, @"my_powr\\(") == 2, "a function whose name ends in powr is kept");
        expect(count_of(source, @"fast::powr\\(base\\.x") == 1, "a qualified call is kept");
    }
}

void expect_close(Color actual, Color wanted, float tolerance, const std::string &what)
{
    const float difference = std::max({fabsf(actual.r - wanted.r), fabsf(actual.g - wanted.g),
                                       fabsf(actual.b - wanted.b), fabsf(actual.a - wanted.a)});
    char text[120];
    snprintf(text, sizeof(text), " differs by %g, tolerance %g", difference, tolerance);
    expect(difference <= tolerance, what + text);
}

void test_rewritten_powers_draw_the_same_values()
{
    NSString *precise = patched(k_power_fragment);
    if (precise == nil)
        return;
    const Pixels wanted = render(precise, patched_state(0, 0, 0, 0));
    expect(wanted.target[0].r > 0.01f && wanted.target[0].a > 0.4f, "the precise powers are drawn");
    for (const char *name : {"exp2", "fast"}) {
        NSString *source = patched(metal_pack_source_with_power(k_power_fragment, power_named(name)));
        if (source == nil)
            continue;
        const Pixels pixels = render(source, patched_state(0, 0, 0, 0));
        expect_close(pixels.target[0], wanted.target[0], 1e-5f, std::string(name) + ": the powers");
        expect_color(pixels.target[1], wanted.target[1], std::string(name) + ": the values that are no bare powr");
    }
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
    {"power function names", test_power_function_names},
    {"precise power keeps the source", test_precise_power_keeps_the_source},
    {"a power definition without its place gives no source", test_a_power_definition_without_its_place_gives_no_source},
    {"power calls are rewritten", test_power_calls_are_rewritten},
    {"rewritten powers draw the same values", test_rewritten_powers_draw_the_same_values},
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
