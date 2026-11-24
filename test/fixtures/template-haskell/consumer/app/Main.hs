{-# LANGUAGE TemplateHaskell #-}
module Main (main) where

import Doubling (doubled)
import Generator (factorial)

main :: IO ()
main = print ($(factorial 5) + $(doubled 4) :: Integer)
