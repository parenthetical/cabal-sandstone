#include "add.h"
#include <offset.h>

int64_t extra_sources_add(int64_t a, int64_t b)
{
    return a + b + EXTRA_SOURCES_OFFSET;
}
