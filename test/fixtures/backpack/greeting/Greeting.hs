module Greeting (greeting) where

import Name (name)

greeting :: String
greeting = "hello, " ++ name
