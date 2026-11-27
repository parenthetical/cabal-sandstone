{-# LANGUAGE CPP #-}
module Main (main) where

main :: IO ()
#ifdef FROM_IMPORTED_PROJECT_FILE
main = putStrLn "built with the imported project file"
#else
main = putStrLn "built without the imported project file"
#endif
