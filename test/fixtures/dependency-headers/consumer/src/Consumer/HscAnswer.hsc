-- | hsc2hs runs in the configure derivation and compiles a C program
-- that includes provider's header.
module Consumer.HscAnswer (hscAnswer) where

#include "provider.h"

hscAnswer :: Int
hscAnswer = #{const PROVIDER_ANSWER}
