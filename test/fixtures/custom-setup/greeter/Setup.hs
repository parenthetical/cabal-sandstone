import Banner (banner)
import Distribution.Simple (defaultMain)

main :: IO ()
main = putStrLn banner >> defaultMain
