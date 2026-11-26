module Main (main) where

import Network.Socket (SockAddr (SockAddrInet), tupleToHostAddress)

main :: IO ()
main = print (SockAddrInet 80 (tupleToHostAddress (127, 0, 0, 1)))
