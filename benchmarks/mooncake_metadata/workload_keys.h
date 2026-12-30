#pragma once

#include <algorithm>
#include <charconv>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <stdexcept>
#include <string>
#include <string_view>

namespace metadata_bench {

inline std::string FormatKey(uint64_t id, std::size_t bytes) {
    constexpr std::string_view prefix = "metadata-bench/";
    char digits[std::numeric_limits<uint64_t>::digits10 + 1];
    const auto end = std::to_chars(digits, digits + sizeof(digits), id).ptr;
    const auto width = static_cast<std::size_t>(end - digits);
    if (bytes < prefix.size() + width) {
        throw std::invalid_argument("--key_bytes must be at least " +
                                    std::to_string(prefix.size() + width) +
                                    " for key ID " + std::to_string(id));
    }
    std::string key(bytes, '0');
    std::copy(prefix.begin(), prefix.end(), key.begin());
    std::copy(digits, end, key.data() + bytes - width);
    return key;
}

}  // namespace metadata_bench
