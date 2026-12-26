#include "metal_vertex_fetch.h"

#include <set>
#include <string>
#include <unordered_map>

namespace {

constexpr uint32_t k_first_constant = 64, k_constants_per_element = 8;
constexpr uint32_t k_exact_float_integers = 1u << 24;
constexpr uint32_t k_restart_index = 0xffffffffu;
constexpr size_t k_function_indent = 4;
enum : uint32_t { k_constant_element, k_constant_unpack, k_constant_denominator, k_constant_stride, k_constant_native,
                k_constant_gaps };

constexpr int k_no_element = -1;

struct FetchSite {
    int element = k_no_element;
    bool reads_vertex_index = false;
};

struct FetchRewriter {
    std::string fetch, output;
    std::unordered_map<std::string, uint32_t> stream_elements;
    std::unordered_map<std::string, std::string> runtime_swizzles;
    std::set<std::string> vertex_index_registers;
    std::string previous_line;
    FetchSite site;
    uint32_t elements = 0, native_elements = 0, sites = 0, guards = 0;
    bool in_loop_code = false, is_supported = true;

    void rewrite_line(const std::string &line);
    void open_site(const std::string &line);
    void read_site_index(const std::string &line);
    void track_registers(const std::string &line);
    void track_swizzles(const std::string &line);
    void write_guard(const std::string &line);
    void write_fixed(const std::string &line);
    std::string with_runtime_constants(std::string line) const;
    std::string fixed_operand(const std::string &member, const std::string &index);
};

bool starts_with(const std::string &text, const char *prefix) { return text.rfind(prefix, 0) == 0; }

std::string trimmed(const std::string &line)
{
    const size_t start = line.find_first_not_of(' ');
    return start == std::string::npos ? std::string() : line.substr(start);
}

std::string between(const std::string &text, const std::string &before, const std::string &after)
{
    const size_t start = text.find(before);
    if (start == std::string::npos)
        return {};
    const size_t from = start + before.size(), end = text.find(after, from);
    return end == std::string::npos ? std::string() : text.substr(from, end - from);
}

std::string fetch_expression(const std::string &source)
{
    const std::string member = between(source, "constant XeVertexFetch* ", " [[id(");
    return member.empty() ? std::string() : "(*spvDescriptorSet0." + member + ")";
}

int literal_element(const std::string &digits)
{
    const bool is_literal = !digits.empty() && digits.size() <= 2 &&
                            digits.find_first_not_of("0123456789") == std::string::npos;
    const int element = is_literal ? std::stoi(digits) : k_no_element;
    return element < (int)k_metal_vertex_elements ? element : k_no_element;
}

std::string constant_name(const char *kind, uint32_t element)
{
    return "h3_" + std::string(kind) + "_" + std::to_string(element);
}

uint32_t constant_index(uint32_t element, uint32_t kind)
{
    return k_first_constant + element * k_constants_per_element + kind;
}

std::string constant_declaration(const char *type, const char *kind, uint32_t element, uint32_t index)
{
    return "constant " + std::string(type) + " " + constant_name(kind, element) + " [[function_constant(" +
           std::to_string(constant_index(element, index)) + ")]];\n";
}

std::string layout_declarations(const FetchRewriter &rewriter)
{
    std::string constants, attributes;
    for (uint32_t k = 0; k < k_metal_vertex_elements; k++) {
        if ((rewriter.elements & (1u << k)) == 0)
            continue;
        constants += constant_declaration("uint4", "element", k, k_constant_element);
        constants += constant_declaration("uint4", "unpack", k, k_constant_unpack);
        constants += constant_declaration("float4", "denominator", k, k_constant_denominator);
        constants += constant_declaration("uint", "stride_endian", k, k_constant_stride);
        constants += constant_declaration("bool", "gaps", k, k_constant_gaps);
        if ((rewriter.native_elements & (1u << k)) == 0)
            continue;
        constants += constant_declaration("bool", "native", k, k_constant_native);
        attributes += "    uint4 " + constant_name("words", k) + " [[attribute(" + std::to_string(k) +
                      "), function_constant(" + constant_name("native", k) + ")]];\n";
    }
    if (attributes.empty())
        return constants;
    return constants + "\nstruct H3VertexWords\n{\n" + attributes + "};\n";
}

uint32_t format_words(const xe_vertex_unpack &unpack)
{
    uint32_t words = 0;
    for (uint32_t c = 0; c < 4; c++) {
        const uint32_t width = (unpack.widths >> (8 * c)) & 0xffu, word = (unpack.layout >> (8 * c + 5)) & 7u;
        if (width != 0 && word + 1 > words)
            words = word + 1;
    }
    return words;
}

bool selects_missing_component(const xe_vertex_element &element, const xe_vertex_unpack &unpack)
{
    const bool has_swizzle = (element.flags & XE_VF_HAS_SWIZZLE) != 0;
    for (uint32_t c = 0; c < 4; c++) {
        const uint32_t source = has_swizzle ? (element.flags >> (XE_VF_SWIZZLE_SHIFT + 3 * c)) & 7u : c;
        if (source < 4 && ((unpack.widths >> (8 * source)) & 0xffu) == 0)
            return true;
    }
    return false;
}

uint32_t element_words(const xe_vertex_element &element)
{
    xe_vertex_unpack unpack;
    float denominator[4];
    xe_vertex_unpack_fill(element.format, element.flags, &unpack, denominator);
    return format_words(unpack);
}

bool is_native_element(const MetalVertexElementLayout &e, const xe_vertex_stream &stream, uint32_t vertex_end)
{
    const uint32_t bytes = 4 * element_words(e.element), stride = e.stride_endian & 0xffffu;
    const uint32_t offset = e.element.offset_bytes;
    if (bytes == 0 || stride == 0 || ((stride | offset | stream.address_lo) & 3u) != 0 || offset + bytes > stride)
        return false;
    return (uint64_t)(vertex_end - 1) * stride + offset + bytes <= stream.size_bytes;
}

} // namespace

MetalFixedVertexSource metal_fixed_vertex_source(NSString *generic_source, NSString *function_name)
{
    if (generic_source == nil)
        return {};
    const std::string source = generic_source.UTF8String, name = function_name.UTF8String;
    const std::string signature = "vertex " + name + "_out " + name + "(";
    const size_t entry = source.find("\n" + signature);
    FetchRewriter rewriter;
    rewriter.fetch = fetch_expression(source);
    if (entry == std::string::npos || rewriter.fetch.empty())
        return {};
    for (size_t start = entry + 1; start < source.size();) {
        const size_t end = std::min(source.find('\n', start), source.size());
        rewriter.rewrite_line(source.substr(start, end - start));
        start = end + 1;
    }
    std::string body = rewriter.output;
    const bool complete = rewriter.is_supported && rewriter.sites != 0 && rewriter.guards == rewriter.sites &&
                          source.substr(0, entry).find(rewriter.fetch) == std::string::npos;
    if (!complete)
        return {};
    if (rewriter.native_elements != 0)
        body.insert(signature.size(), "H3VertexWords h3_in [[stage_in]], ");
    MetalFixedVertexSource fixed;
    fixed.source = @((source.substr(0, entry + 1) + layout_declarations(rewriter) + "\n" + body).c_str());
    fixed.elements = rewriter.elements;
    fixed.native_elements = rewriter.native_elements;
    return fixed;
}

void FetchRewriter::rewrite_line(const std::string &line)
{
    open_site(line);
    read_site_index(line);
    track_registers(line);
    track_swizzles(line);
    write_guard(line);
    write_fixed(line);
    previous_line = line;
}

void FetchRewriter::open_site(const std::string &line)
{
    const std::string stream = between(line, "uint ", " = " + fetch + ".element[");
    const std::string element = between(line, " = " + fetch + ".element[", "u].x & 15u;");
    if (stream.empty() || element.empty())
        return;
    site = {};
    site.element = literal_element(element);
    if (site.element == k_no_element) {
        is_supported = false;
        return;
    }
    stream_elements[stream] = (uint32_t)site.element;
    elements |= 1u << site.element;
    sites++;
}

void FetchRewriter::read_site_index(const std::string &line)
{
    const std::string index = between(line, " = int(floor(", "));");
    if (index.empty() || index.size() < 3 || index.substr(index.size() - 2) != ".x")
        return;
    site.reads_vertex_index = !in_loop_code && vertex_index_registers.count(index.substr(0, index.size() - 2)) != 0;
}

void FetchRewriter::track_registers(const std::string &line)
{
    const std::string statement = trimmed(line);
    if (starts_with(statement, "for (") || starts_with(statement, "while (") || statement == "do")
        in_loop_code = true;
    const size_t assignment = statement.find(" = ");
    if (assignment == std::string::npos || statement[0] != 'r')
        return;
    const size_t name_end = statement.find_first_of(".[ ");
    const std::string target = statement.substr(0, name_end), value = statement.substr(assignment + 3);
    if (statement[name_end] == '.' && statement.substr(name_end, assignment - name_end).find('x') == std::string::npos)
        return;
    const bool always_runs = line.size() - statement.size() == k_function_indent;
    const std::string copied = between(value, "float4(", ".x, ");
    const bool copies_index = starts_with(value, "float4(") && vertex_index_registers.count(copied) != 0;
    const bool loads_index = starts_with(value, "float4(float(int(gl_VertexIndex) + int(");
    const bool keeps_index = copies_index && copied == target;
    if (loads_index || keeps_index || (copies_index && always_runs))
        vertex_index_registers.insert(target);
    else
        vertex_index_registers.erase(target);
}

void FetchRewriter::track_swizzles(const std::string &line)
{
    const std::string selector = between(line, "uint ", " = extract_bits(" + fetch + ".element[");
    if (!selector.empty())
        runtime_swizzles[selector] = line.substr(line.find("extract_bits("), line.rfind(';') - line.find("extract_bits("));
}

void FetchRewriter::write_guard(const std::string &line)
{
    const std::string statement = trimmed(line), words = between(previous_line, "uint4 ", ";");
    if (site.element == k_no_element || !starts_with(statement, "if (_") ||
        statement.find(" <= " + fetch + ".stream[") == std::string::npos)
        return;
    guards += words.empty() ? 0 : 1;
    if (!site.reads_vertex_index || words.empty())
        return;
    const std::string indent(line.size() - statement.size(), ' ');
    native_elements |= 1u << site.element;
    output += indent + "if (" + constant_name("native", (uint32_t)site.element) + ")\n" + indent + "{\n" + indent +
              "    " + words + " = h3_in." + constant_name("words", (uint32_t)site.element) + ";\n" + indent + "}\n" +
              indent + "else\n";
}

void FetchRewriter::write_fixed(const std::string &line)
{
    size_t copied = 0;
    for (size_t at = line.find(fetch + "."); at != std::string::npos; at = line.find(fetch + ".", at + 1)) {
        const size_t member = at + fetch.size() + 1, open = line.find('[', member), close = line.find(']', open);
        const std::string operand = fixed_operand(line.substr(member, open - member),
                                                  line.substr(open + 1, close - open - 1));
        const bool is_stream = line.compare(member, 6, "stream") == 0;
        if (operand.empty() || (is_stream && line.compare(close + 1, 2, ".w") != 0))
            continue;
        output += line.substr(copied, at - copied) + operand;
        copied = close + (is_stream ? 3 : 1);
    }
    output += with_runtime_constants(line.substr(copied)) + "\n";
}

std::string FetchRewriter::with_runtime_constants(std::string line) const
{
    const std::string test = " == 5u)";
    for (size_t at = line.find(test); at != std::string::npos; at = line.find(test, at + 1)) {
        const size_t open = line.rfind('(', at);
        const auto found = runtime_swizzles.find(line.substr(open + 1, at - open - 1));
        if (found == runtime_swizzles.end())
            continue;
        line.replace(open + 1, at - open - 1, found->second);
        at = open + 1 + found->second.size();
    }
    return line;
}

std::string FetchRewriter::fixed_operand(const std::string &member, const std::string &index)
{
    if (member == "stream") {
        const auto found = stream_elements.find(index);
        is_supported &= found != stream_elements.end();
        return is_supported ? constant_name("stride_endian", found->second) : std::string();
    }
    const int element = !index.empty() && index.back() == 'u' ? literal_element(index.substr(0, index.size() - 1))
                                                              : k_no_element;
    if (element == k_no_element) {
        is_supported = false;
        return {};
    }
    const uint32_t k = (uint32_t)element;
    const std::string constant = constant_name(member.c_str(), k);
    if (member != "unpack")
        return constant;
    return "uint4(" + constant + ".xyz, " + constant_name("gaps", k) + " ? " + fetch + ".unpack[" + index + "].w : " +
           constant + ".w)";
}

MetalVertexLayout metal_vertex_layout(const xe_vertex_fetch &fetch, uint32_t elements)
{
    MetalVertexLayout layout = {};
    layout.elements = elements;
    for (uint32_t k = 0; k < k_metal_vertex_elements; k++)
        if ((elements & (1u << k)) != 0)
            layout.element[k] = {fetch.element[k], fetch.stream[fetch.element[k].stream & 15u].stride_endian};
    return layout;
}

MetalIndexRange metal_index_range(const uint32_t *indices, uint32_t count)
{
    uint32_t first = k_restart_index, last = 0, restarts = 0;
    for (uint32_t i = 0; i < count; i++) {
        const uint32_t index = indices[i], is_restart = index == k_restart_index;
        const uint32_t counted = is_restart ? 0u : index;
        first = index < first ? index : first;
        last = counted > last ? counted : last;
        restarts |= is_restart;
    }
    return {first, last, restarts != 0};
}

uint32_t metal_vertex_end(const MetalIndexRange &range, int32_t vertex_offset, bool is_strip)
{
    const int64_t first = (int64_t)range.first + vertex_offset, end = (int64_t)range.last + vertex_offset + 1;
    const bool is_proven = range.first != k_restart_index && first >= 0 && end <= UINT32_MAX &&
                           (is_strip || !range.has_restart);
    return is_proven ? (uint32_t)end : 0;
}

uint32_t metal_native_elements(const MetalVertexLayout &layout, const xe_vertex_fetch &fetch, uint32_t candidates,
                               uint32_t vertex_end)
{
    if (vertex_end == 0 || vertex_end > k_exact_float_integers)
        return 0;
    uint32_t native = 0;
    for (uint32_t k = 0; k < k_metal_vertex_elements; k++) {
        const MetalVertexElementLayout &e = layout.element[k];
        if ((candidates & (1u << k)) != 0 && is_native_element(e, fetch.stream[e.element.stream & 15u], vertex_end))
            native |= 1u << k;
    }
    return native;
}

MTLFunctionConstantValues *metal_vertex_layout_constants(const MetalVertexLayout &layout)
{
    MTLFunctionConstantValues *values = [MTLFunctionConstantValues new];
    for (uint32_t k = 0; k < k_metal_vertex_elements; k++) {
        if ((layout.elements & (1u << k)) == 0)
            continue;
        const MetalVertexElementLayout &e = layout.element[k];
        xe_vertex_unpack unpack;
        float denominator[4];
        xe_vertex_unpack_fill(e.element.format, e.element.flags, &unpack, denominator);
        const bool native = (layout.native & (1u << k)) != 0, gaps = selects_missing_component(e.element, unpack);
        [values setConstantValue:&e.element type:MTLDataTypeUInt4 atIndex:constant_index(k, k_constant_element)];
        [values setConstantValue:&unpack type:MTLDataTypeUInt4 atIndex:constant_index(k, k_constant_unpack)];
        [values setConstantValue:denominator type:MTLDataTypeFloat4 atIndex:constant_index(k, k_constant_denominator)];
        [values setConstantValue:&e.stride_endian type:MTLDataTypeUInt atIndex:constant_index(k, k_constant_stride)];
        [values setConstantValue:&native type:MTLDataTypeBool atIndex:constant_index(k, k_constant_native)];
        [values setConstantValue:&gaps type:MTLDataTypeBool atIndex:constant_index(k, k_constant_gaps)];
    }
    return values;
}

MTLVertexDescriptor *metal_vertex_descriptor(const MetalVertexLayout &layout)
{
    if (layout.native == 0)
        return nil;
    static const MTLVertexFormat formats[] = {MTLVertexFormatInvalid, MTLVertexFormatUInt, MTLVertexFormatUInt2,
                                              MTLVertexFormatUInt3, MTLVertexFormatUInt4};
    MTLVertexDescriptor *descriptor = [MTLVertexDescriptor vertexDescriptor];
    for (uint32_t k = 0; k < k_metal_vertex_elements; k++) {
        if ((layout.native & (1u << k)) == 0)
            continue;
        const MetalVertexElementLayout &e = layout.element[k];
        const uint32_t buffer = k_metal_vertex_buffer_base + (e.element.stream & 15u);
        descriptor.attributes[k].format = formats[element_words(e.element)];
        descriptor.attributes[k].offset = e.element.offset_bytes;
        descriptor.attributes[k].bufferIndex = buffer;
        descriptor.layouts[buffer].stride = e.stride_endian & 0xffffu;
    }
    return descriptor;
}
