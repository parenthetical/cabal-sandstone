#include <stdio.h>
#include "HsFFI.h"

/* The export's stub header would declare this. */
extern HsInt64 extra_sources_from_haskell(void);

int main(int argc, char *argv[])
{
    hs_init(&argc, &argv);
    printf("C main: %lld\n", (long long) extra_sources_from_haskell());
    hs_exit();
    return 0;
}
