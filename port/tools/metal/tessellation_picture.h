#pragma once

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include <string>
#include <vector>

#include "../../sdk/d3d/gpu_backend.h"

constexpr uint32_t k_picture_size = 256, k_picture_targets = 4;
constexpr float k_no_color = -1000.0f;
constexpr uint32_t k_picture_format = k_gpu_format_r32g32b32a32_sfloat;

struct Texel {
    float value[4];
};

struct Picture {
    std::vector<Texel> target[k_picture_targets];

    bool is_covered(uint32_t pixel) const { return target[0][pixel].value[0] != k_no_color; }

    uint32_t covered() const
    {
        uint32_t count = 0;
        for (uint32_t i = 0; i < target[0].size(); i++)
            count += is_covered(i) ? 1u : 0u;
        return count;
    }
};

struct Difference {
    uint32_t compared = 0, coverage = 0, values = 0;
    float largest = 0.0f;
};

struct Checks {
    uint32_t made = 0, failed = 0;

    bool expect(bool holds, const std::string &what)
    {
        made++;
        failed += holds ? 0u : 1u;
        printf("%s %s\n", holds ? "ok  " : "FAIL", what.c_str());
        return holds;
    }

    int exit_code() const
    {
        printf("%u checks, %u failures\n", made, failed);
        return failed == 0 ? 0 : 1;
    }
};

class Canvas {
public:
    s_gpu_image *images[k_picture_targets] = {};

    void make(s_gpu_backend *gpu)
    {
        s_gpu_image_desc desc = {};
        desc.view_type = k_gpu_view_2d;
        desc.format = k_picture_format;
        desc.width = desc.height = k_picture_size;
        desc.depth = desc.mip_levels = desc.array_layers = 1;
        desc.usage = k_gpu_image_color_attachment | k_gpu_image_transfer_src;
        for (s_gpu_image *&image : images)
            image = gpu_image_create(gpu, &desc);
        readback_ = gpu_buffer_create(gpu, k_bytes * k_picture_targets, k_gpu_buffer_transfer_dst,
                                      k_gpu_memory_readback);
    }

    void copy_out(s_gpu_backend *gpu) const
    {
        for (uint32_t i = 0; i < k_picture_targets; i++)
            gpu_cmd_copy_image_to_buffer(gpu, images[i], 0, 0, 0, 0, k_picture_size, k_picture_size, readback_,
                                         i * k_bytes);
    }

    Picture read(s_gpu_backend *gpu) const
    {
        const uint8_t *bytes = (const uint8_t *)gpu_buffer_mapped(gpu, readback_);
        Picture picture;
        for (uint32_t i = 0; i < k_picture_targets; i++) {
            picture.target[i].resize(k_pixels);
            memcpy(picture.target[i].data(), bytes + i * k_bytes, k_bytes);
        }
        return picture;
    }

private:
    static constexpr uint32_t k_pixels = k_picture_size * k_picture_size;
    static constexpr uint32_t k_bytes = k_pixels * (uint32_t)sizeof(Texel);
    s_gpu_buffer *readback_ = nullptr;
};

inline float largest_difference(const Picture &a, const Picture &b, uint32_t pixel)
{
    float largest = 0.0f;
    for (uint32_t t = 0; t < k_picture_targets; t++)
        for (uint32_t c = 0; c < 4; c++)
            largest = fmaxf(largest, fabsf(a.target[t][pixel].value[c] - b.target[t][pixel].value[c]));
    return largest;
}

inline Difference difference_of(const Picture &a, const Picture &b, float tolerance)
{
    Difference difference;
    for (uint32_t i = 0; i < a.target[0].size(); i++) {
        if (a.is_covered(i) != b.is_covered(i))
            difference.coverage++;
        if (!a.is_covered(i) || !b.is_covered(i))
            continue;
        const float value = largest_difference(a, b, i);
        difference.compared++;
        difference.values += value > tolerance ? 1u : 0u;
        difference.largest = fmaxf(difference.largest, value);
    }
    return difference;
}

inline float squared_weight_error(const Picture &picture, uint32_t edge)
{
    constexpr float k_edge_band = 0.0004f;
    const uint32_t first_corner = edge, opposite_corner = (edge + 2) % 3;
    float largest = 0.0f;
    for (uint32_t i = 0; i < picture.target[0].size(); i++) {
        const float *weights = picture.target[0][i].value, *squares = picture.target[1][i].value;
        if (!picture.is_covered(i) || weights[opposite_corner] > k_edge_band)
            continue;
        largest = fmaxf(largest, squares[first_corner] - weights[first_corner] * weights[first_corner]);
    }
    return largest;
}

inline uint32_t segments_along(const Picture &picture, uint32_t edge)
{
    const float error = squared_weight_error(picture, edge);
    return error > 0.0f ? (uint32_t)lroundf(0.5f / sqrtf(error)) : 0;
}
