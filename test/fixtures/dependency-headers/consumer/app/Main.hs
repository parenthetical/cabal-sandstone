{-# LANGUAGE CPP #-}
-- | The executable depends on provider through consumer's library only,
-- and gets provider's include directory all the same.
module Main (main) where

#include "provider.h"

import Consumer.CppAnswers (configuredProviderAnswer, providerAnswer)
import Consumer.HscAnswer (hscAnswer)

main :: IO ()
main = print (hscAnswer, providerAnswer, configuredProviderAnswer, PROVIDER_ANSWER :: Int)
