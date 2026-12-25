#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <stdint.h>
#include <stdio.h>
#include <string>

struct Color {
    float r, g, b, a;
};

inline id<MTLDevice> g_device;
inline id<MTLCommandQueue> g_queue;
inline const char *g_test = "";
inline uint32_t g_checks = 0, g_failures = 0;

inline NSString *const k_prelude = @"#include <metal_stdlib>\nusing namespace metal;\n";

inline NSString *const k_full_screen = @R"(
struct full_screen_out
{
    float4 position [[position]];
};
vertex full_screen_out full_screen(uint index [[vertex_id]])
{
    full_screen_out out = {};
    out.position = float4(float2((index << 1) & 2, index & 2) * 2.0 - 1.0, 0.0, 1.0);
    return out;
}
)";

inline bool expect(bool holds, const std::string &what)
{
    g_checks++;
    if (holds)
        return true;
    g_failures++;
    printf("FAIL %s%s%s\n", g_test, g_test[0] != '\0' ? ": " : "", what.c_str());
    return false;
}

inline std::string message_of(NSError *error)
{
    return error != nil ? error.localizedDescription.UTF8String : "no error reported";
}

inline id<MTLFunction> make_function(NSString *source, NSString *name, MTLFunctionConstantValues *constants = nil)
{
    NSError *error = nil;
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = MTLLanguageVersion3_0;
    id<MTLLibrary> library = [g_device newLibraryWithSource:[k_prelude stringByAppendingString:source]
                                                    options:options
                                                      error:&error];
    id<MTLFunction> function = constants != nil
                                   ? [library newFunctionWithName:name constantValues:constants error:&error]
                                   : [library newFunctionWithName:name];
    expect(function != nil, std::string("function ") + name.UTF8String + ": " + message_of(error));
    return function;
}
