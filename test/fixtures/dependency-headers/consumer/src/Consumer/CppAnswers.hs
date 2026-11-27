{-# LANGUAGE CPP #-}
-- | CPP runs in ghc -M in the unit plan and in the compile derivation.
module Consumer.CppAnswers (providerAnswer, configuredProviderAnswer) where

#include "provider.h"
#include "configured-provider.h"

providerAnswer :: Int
providerAnswer = PROVIDER_ANSWER

configuredProviderAnswer :: Int
configuredProviderAnswer = CONFIGURED_PROVIDER_ANSWER
