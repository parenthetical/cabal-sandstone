#include <cstdint>

template <typename Number>
static Number times(Number a, Number b)
{
    return a * b;
}

extern "C" std::int64_t extra_sources_multiply(std::int64_t a, std::int64_t b)
{
    return times(a, b);
}
