#include "metal_pack_pipeline.h"

#include <algorithm>
#include <math.h>
#include <string.h>

namespace {

constexpr uint32_t k_alpha_enable_constant = 0, k_alpha_control_constant = 0x7e36;
constexpr uint32_t k_color_scale_constant = 0x7e30, k_fragcoord_offset_constant = 0x7e34;
constexpr uint32_t k_alpha_enable_bit = 0x80, k_alpha_function_and_reference = 0xff07;
constexpr int32_t k_least_exponent_bias = -32, k_greatest_exponent_bias = 31;
constexpr uint32_t k_spirv_header_words = 5, k_spirv_execution_mode_words = 3, k_spirv_local_size_words = 6;
constexpr uint32_t k_spirv_execution_mode = 16, k_spirv_function = 54, k_spirv_local_size = 17;

constexpr MetalMathMode k_math_modes[] = {
    {"safe", MTLMathModeSafe, MTLMathFloatingPointFunctionsPrecise},
    {"relaxed", MTLMathModeRelaxed, MTLMathFloatingPointFunctionsPrecise},
    {"relaxed-fast-functions", MTLMathModeRelaxed, MTLMathFloatingPointFunctionsFast},
    {"fast", MTLMathModeFast, MTLMathFloatingPointFunctionsFast},
};

constexpr MetalPowerFunction k_power_functions[] = {
    {"exp2", "h3_powr(",
     "template <typename T> static inline __attribute__((always_inline)) T h3_powr(T x, T y)\n"
     "{\n"
     "    return exp2(y * log2(x));\n"
     "}\n"},
    {"precise", nullptr, nullptr},
    {"fast", "fast::powr(", nullptr},
};

NSString *const k_power_call = @"(?<![:\\w])powr\\(";
NSString *const k_metal_namespace = @"using namespace metal;\n";
NSString *const k_coordinate = @"gl_FragCoord";
NSString *const k_coordinate_parameter = @"float4 gl_FragCoord [[position]]";

struct ColorOutput {
    NSString *field;
    uint32_t attachment;
};

struct FragmentShape {
    bool is_known = false;
    bool reads_coordinate = false;
    std::vector<ColorOutput> outputs;
    NSUInteger entry = 0, body = 0, result = 0;
};

NSArray<NSTextCheckingResult *> *matches(NSString *pattern, NSString *text, NSRange range);
NSString *group(NSString *text, NSTextCheckingResult *match, NSUInteger index);
NSString *vector_type(uint32_t components);
NSString *padding_name(uint32_t location);
NSString *resized_value(NSString *field, uint32_t from, uint32_t to);
NSString *detach_field(NSMutableString *source, NSString *struct_name, uint32_t location);
FragmentShape fragment_shape(NSString *source, NSString *function_name);
bool read_outputs(FragmentShape &shape, NSString *source, NSString *result_type);
NSArray<NSTextCheckingResult *> *color_members(NSString *source, NSRange struct_body);
bool is_assigned_once(NSString *source, NSString *field);
NSUInteger match_count(NSString *pattern, NSString *text, NSUInteger start = 0);
bool read_result(FragmentShape &shape, NSString *source);
bool read_coordinate(FragmentShape &shape, NSString *source, NSString *parameters);
NSString *scaled_outputs(const FragmentShape &shape);
NSString *scale_name(uint32_t attachment);
NSString *constant_declarations(const FragmentShape &shape);
NSString *declared_constant(NSString *name, uint32_t index);
MTLSize declared_threadgroup_size(const uint32_t *spirv, size_t word_count);
bool is_within(MTLSize threadgroup, NSUInteger max_total_threads);

}

NSRange metal_struct_body(NSString *source, NSString *struct_name)
{
    const NSRange head = [source rangeOfString:[NSString stringWithFormat:@"struct %@\n{", struct_name]];
    if (head.location == NSNotFound)
        return NSMakeRange(NSNotFound, 0);
    const NSUInteger start = NSMaxRange(head);
    const NSRange end = [source rangeOfString:@"\n};" options:0 range:NSMakeRange(start, source.length - start)];
    if (end.location == NSNotFound)
        return NSMakeRange(NSNotFound, 0);
    return NSMakeRange(start, end.location - start);
}

MetalStageInterface metal_stage_interface(NSString *source, NSString *struct_name)
{
    MetalStageInterface interface;
    const NSRange body = metal_struct_body(source, struct_name);
    if (body.location == NSNotFound)
        return interface;
    for (NSTextCheckingResult *match in matches(@"float([2-4])? \\w+ \\[\\[user\\(locn(\\d+)\\)", source, body)) {
        const uint32_t location = (uint32_t)group(source, match, 2).integerValue;
        NSString *components = group(source, match, 1);
        if (location < k_metal_stage_locations)
            interface.components[location] = components != nil ? (uint8_t)components.integerValue : 1;
    }
    for (NSTextCheckingResult *match in matches(@"\\[\\[color\\((\\d+)\\)", source, body))
        interface.color_outputs |= 1u << group(source, match, 1).integerValue;
    return interface;
}

std::vector<MetalStageAttribute> metal_stage_attributes(NSString *source, NSString *struct_name)
{
    std::vector<MetalStageAttribute> attributes;
    const NSRange body = metal_struct_body(source, struct_name);
    if (body.location == NSNotFound)
        return attributes;
    for (NSTextCheckingResult *match in matches(@"(\\w+) \\[\\[attribute\\((\\d+)\\)\\]\\];", source, body))
        attributes.push_back({group(source, match, 1), (uint32_t)group(source, match, 2).integerValue});
    return attributes;
}

NSString *metal_stage_padding_member(uint32_t location, uint32_t components)
{
    return [NSString stringWithFormat:@"\n    %@ %@ [[user(locn%u)]];", vector_type(components), padding_name(location),
                                      location];
}

NSString *metal_matched_vertex_source(NSString *source, NSString *function_name,
                                      const MetalStageInterface &fragment_inputs)
{
    NSString *struct_name = [function_name stringByAppendingString:@"_out"];
    if (metal_struct_body(source, struct_name).location == NSNotFound)
        return nil;
    const MetalStageInterface outputs = metal_stage_interface(source, struct_name);
    NSMutableString *matched = [source mutableCopy];
    NSMutableString *padding = [NSMutableString string], *copies = [NSMutableString string];
    for (uint32_t location = 0; location < k_metal_stage_locations; location++) {
        const uint32_t written = outputs.components[location], read = fragment_inputs.components[location];
        if (read == 0 || read == written)
            continue;
        [padding appendString:metal_stage_padding_member(location, read)];
        if (written != 0)
            [copies appendFormat:@"out.%@ = %@; ", padding_name(location),
                                 resized_value(detach_field(matched, struct_name, location), written, read)];
    }
    [matched insertString:padding atIndex:NSMaxRange(metal_struct_body(matched, struct_name))];
    if (copies.length != 0)
        [matched replaceOccurrencesOfString:@"return out;"
                                 withString:[NSString stringWithFormat:@"{ %@return out; }", copies]
                                    options:0
                                      range:NSMakeRange(0, matched.length)];
    return matched;
}

bool metal_pack_module_is_drawable(NSString *source) { return ![source containsString:@"spvBufferSizeConstants"]; }

NSString *metal_pack_fragment_source(NSString *source, NSString *function_name)
{
    const FragmentShape shape = fragment_shape(source, function_name);
    if (!shape.is_known)
        return nil;
    NSMutableString *patched = [source mutableCopy];
    if (!shape.outputs.empty())
        [patched insertString:scaled_outputs(shape) atIndex:shape.result];
    if (shape.reads_coordinate)
        [patched insertString:@"    gl_FragCoord.xy += float2(h3_coordinate_offset_x, h3_coordinate_offset_y);\n"
                      atIndex:shape.body];
    [patched insertString:constant_declarations(shape) atIndex:shape.entry];
    return patched;
}

MetalPackFragmentConstants metal_pack_fragment_constants(const s_gpu_graphics_state &state)
{
    MetalPackFragmentConstants constants;
    constants.alpha_control = (uint32_t)state.fragcoord_offset[0] >> 16;
    constants.fragcoord_offset[0] = (float)(int16_t)state.fragcoord_offset[0];
    constants.fragcoord_offset[1] = (float)state.fragcoord_offset[1];
    for (uint32_t i = 0; i < GPU_MAX_COLOR_ATTACHMENTS; i++) {
        const int32_t bias = std::clamp(state.color_exp_bias[i], k_least_exponent_bias, k_greatest_exponent_bias);
        constants.color_scale[i] = ldexpf(1.0f, bias);
    }
    return constants;
}

MTLFunctionConstantValues *metal_pack_constant_values(const MetalPackFragmentConstants &constants)
{
    MTLFunctionConstantValues *values = [MTLFunctionConstantValues new];
    const BOOL alpha_enable = (constants.alpha_control & k_alpha_enable_bit) != 0;
    const uint32_t alpha_control = constants.alpha_control & k_alpha_function_and_reference;
    [values setConstantValue:&alpha_enable type:MTLDataTypeBool atIndex:k_alpha_enable_constant];
    [values setConstantValue:&alpha_control type:MTLDataTypeUInt atIndex:k_alpha_control_constant];
    [values setConstantValues:constants.color_scale
                         type:MTLDataTypeFloat
                    withRange:NSMakeRange(k_color_scale_constant, GPU_MAX_COLOR_ATTACHMENTS)];
    [values setConstantValues:constants.fragcoord_offset
                         type:MTLDataTypeFloat
                    withRange:NSMakeRange(k_fragcoord_offset_constant, 2)];
    return values;
}

void metal_pack_mask_missing_outputs(MTLRenderPipelineDescriptor *descriptor, uint32_t color_outputs)
{
    for (uint32_t i = 0; i < GPU_MAX_COLOR_ATTACHMENTS; i++) {
        if ((color_outputs & (1u << i)) != 0)
            continue;
        descriptor.colorAttachments[i].writeMask = MTLColorWriteMaskNone;
        descriptor.colorAttachments[i].blendingEnabled = NO;
    }
}

MetalPackStrides metal_pack_selected_strides(const uint32_t (&strides)[XENOS_VERTEX_MAX_STREAMS], uint32_t stream_mask)
{
    MetalPackStrides selected;
    for (uint32_t s = 0; s < XENOS_VERTEX_MAX_STREAMS; s++)
        selected.stream[s] = (stream_mask & (1u << s)) != 0 ? strides[s] : 0;
    return selected;
}

MTLSize metal_pack_threadgroup_size(const uint32_t *spirv, size_t word_count, MTLSize fallback,
                                    NSUInteger max_total_threads)
{
    const MTLSize declared = declared_threadgroup_size(spirv, word_count);
    return is_within(declared, max_total_threads) ? declared : fallback;
}

const uint32_t *metal_pack_execution_mode(const uint32_t *spirv, size_t word_count, uint32_t mode)
{
    for (size_t at = k_spirv_header_words; at < word_count;) {
        const uint32_t operation = spirv[at] & 0xffff, words = spirv[at] >> 16;
        if (words == 0 || at + words > word_count || operation == k_spirv_function)
            break;
        if (operation == k_spirv_execution_mode && words >= k_spirv_execution_mode_words && spirv[at + 2] == mode)
            return spirv + at;
        at += words;
    }
    return nullptr;
}

const MetalMathMode *metal_math_mode(const char *name)
{
    if (name == nullptr || name[0] == '\0')
        return &k_math_modes[0];
    for (const MetalMathMode &mode : k_math_modes)
        if (strcmp(name, mode.name) == 0)
            return &mode;
    return nullptr;
}

const MetalPowerFunction *metal_power_function(const char *name)
{
    if (name == nullptr || name[0] == '\0')
        return &k_power_functions[0];
    for (const MetalPowerFunction &power : k_power_functions)
        if (strcmp(name, power.name) == 0)
            return &power;
    return nullptr;
}

NSString *metal_pack_source_with_power(NSString *source, const MetalPowerFunction &power)
{
    if (power.call == nullptr)
        return source;
    NSString *rewritten = [source stringByReplacingOccurrencesOfString:k_power_call
                                                            withString:@(power.call)
                                                               options:NSRegularExpressionSearch
                                                                 range:NSMakeRange(0, source.length)];
    if (power.definition == nullptr || [rewritten isEqualToString:source])
        return rewritten;
    const NSRange metal_namespace = [rewritten rangeOfString:k_metal_namespace];
    if (metal_namespace.location == NSNotFound)
        return source;
    return [rewritten stringByReplacingCharactersInRange:NSMakeRange(NSMaxRange(metal_namespace), 0)
                                              withString:@(power.definition)];
}

void metal_set_math_mode(MTLCompileOptions *options, const MetalMathMode &mode)
{
    if ([options respondsToSelector:@selector(setMathMode:)] &&
        [options respondsToSelector:@selector(setMathFloatingPointFunctions:)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability"
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
        options.mathMode = mode.mode;
        options.mathFloatingPointFunctions = mode.functions;
#pragma clang diagnostic pop
    } else {
        options.fastMathEnabled = mode.mode == MTLMathModeFast;
    }
}

namespace {

NSArray<NSTextCheckingResult *> *matches(NSString *pattern, NSString *text, NSRange range)
{
    NSRegularExpression *expression =
        [NSRegularExpression regularExpressionWithPattern:pattern
                                                  options:NSRegularExpressionAnchorsMatchLines
                                                    error:nil];
    return [expression matchesInString:text options:0 range:range];
}

NSString *group(NSString *text, NSTextCheckingResult *match, NSUInteger index)
{
    const NSRange range = [match rangeAtIndex:index];
    return range.location != NSNotFound ? [text substringWithRange:range] : nil;
}

NSString *vector_type(uint32_t components)
{
    return components == 1 ? @"float" : [NSString stringWithFormat:@"float%u", components];
}

NSString *padding_name(uint32_t location) { return [NSString stringWithFormat:@"h3_pad_locn%u", location]; }

NSString *resized_value(NSString *field, uint32_t from, uint32_t to)
{
    if (to < from)
        return [NSString stringWithFormat:@"out.%@.%@", field, [@"xyzw" substringToIndex:to]];
    NSMutableString *value = [NSMutableString stringWithFormat:@"%@(out.%@", vector_type(to), field];
    for (uint32_t i = from; i < to; i++)
        [value appendString:@", 0.0"];
    return [value stringByAppendingString:@")"];
}

NSString *detach_field(NSMutableString *source, NSString *struct_name, uint32_t location)
{
    NSString *pattern = [NSString stringWithFormat:@"(\\w+) \\[\\[user\\(locn%u\\)[^\\]]*\\]\\];", location];
    NSTextCheckingResult *match = matches(pattern, source, metal_struct_body(source, struct_name)).firstObject;
    NSString *field = group(source, match, 1);
    [source replaceCharactersInRange:match.range withString:[field stringByAppendingString:@";"]];
    return field;
}

FragmentShape fragment_shape(NSString *source, NSString *function_name)
{
    FragmentShape shape;
    NSString *pattern = [NSString stringWithFormat:@"^fragment (\\w+) %@\\((.*)\\)\\n\\{\\n", function_name];
    NSArray<NSTextCheckingResult *> *entries = matches(pattern, source, NSMakeRange(0, source.length));
    if (entries.count != 1)
        return shape;
    NSTextCheckingResult *entry = entries.firstObject;
    shape.entry = entry.range.location;
    shape.body = NSMaxRange(entry.range);
    shape.is_known = read_outputs(shape, source, group(source, entry, 1)) && read_result(shape, source) &&
                     read_coordinate(shape, source, group(source, entry, 2));
    return shape;
}

bool read_outputs(FragmentShape &shape, NSString *source, NSString *result_type)
{
    const NSRange members = metal_struct_body(source, result_type);
    if (members.location == NSNotFound)
        return [result_type isEqualToString:@"void"];
    NSArray<NSTextCheckingResult *> *colors = color_members(source, members);
    if (colors.count != matches(@"\\[\\[color\\(", source, members).count)
        return false;
    for (NSTextCheckingResult *color in colors) {
        const ColorOutput output = {group(source, color, 1), (uint32_t)group(source, color, 2).integerValue};
        if (!is_assigned_once(source, output.field))
            return false;
        shape.outputs.push_back(output);
    }
    return true;
}

NSArray<NSTextCheckingResult *> *color_members(NSString *source, NSRange struct_body)
{
    return matches(@"^    float[2-4]? (\\w+) \\[\\[color\\(([0-3])\\)\\]\\];$", source, struct_body);
}

bool is_assigned_once(NSString *source, NSString *field)
{
    NSString *use = [NSString stringWithFormat:@"\\bout\\.%@\\b", field];
    NSString *assignment = [NSString stringWithFormat:@"^    out\\.%@ = ", field];
    return match_count(use, source) == 1 && match_count(assignment, source) == 1;
}

NSUInteger match_count(NSString *pattern, NSString *text, NSUInteger start)
{
    return matches(pattern, text, NSMakeRange(start, text.length - start)).count;
}

bool read_result(FragmentShape &shape, NSString *source)
{
    if (shape.outputs.empty())
        return true;
    NSArray<NSTextCheckingResult *> *results =
        matches(@"^    return out;$", source, NSMakeRange(shape.body, source.length - shape.body));
    if (results.count != 1 || match_count(@"\\breturn\\b", source, shape.body) != 1)
        return false;
    shape.result = results.firstObject.range.location;
    return true;
}

bool read_coordinate(FragmentShape &shape, NSString *source, NSString *parameters)
{
    shape.reads_coordinate = [parameters containsString:k_coordinate_parameter];
    return shape.reads_coordinate || ![source containsString:k_coordinate];
}

NSString *scaled_outputs(const FragmentShape &shape)
{
    NSMutableString *text = [NSMutableString string];
    for (const ColorOutput &output : shape.outputs)
        [text appendFormat:@"    out.%@ *= %@;\n", output.field, scale_name(output.attachment)];
    return text;
}

NSString *scale_name(uint32_t attachment) { return [NSString stringWithFormat:@"h3_color_scale_%u", attachment]; }

NSString *constant_declarations(const FragmentShape &shape)
{
    NSMutableString *text = [NSMutableString string];
    for (const ColorOutput &output : shape.outputs)
        [text appendString:declared_constant(scale_name(output.attachment),
                                             k_color_scale_constant + output.attachment)];
    if (shape.reads_coordinate) {
        [text appendString:declared_constant(@"h3_coordinate_offset_x", k_fragcoord_offset_constant)];
        [text appendString:declared_constant(@"h3_coordinate_offset_y", k_fragcoord_offset_constant + 1)];
    }
    return text;
}

NSString *declared_constant(NSString *name, uint32_t index)
{
    return [NSString stringWithFormat:@"constant float %@ [[function_constant(%u)]];\n", name, index];
}

MTLSize declared_threadgroup_size(const uint32_t *spirv, size_t word_count)
{
    const uint32_t *size = metal_pack_execution_mode(spirv, word_count, k_spirv_local_size);
    if (size == nullptr || size[0] >> 16 != k_spirv_local_size_words)
        return MTLSizeMake(0, 0, 0);
    return MTLSizeMake(size[3], size[4], size[5]);
}

bool is_within(MTLSize threadgroup, NSUInteger max_total_threads)
{
    if (threadgroup.width == 0 || threadgroup.height == 0 || threadgroup.depth == 0)
        return false;
    return threadgroup.depth <= max_total_threads / threadgroup.width / threadgroup.height;
}

}
