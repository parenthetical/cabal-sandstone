module Generator (factorial) where

import Language.Haskell.TH (Exp, Q, integerL, litE)

-- | The factorial of a number as a literal, computed at compile time.
factorial :: Integer -> Q Exp
factorial n = litE (integerL (product [1 .. n]))
