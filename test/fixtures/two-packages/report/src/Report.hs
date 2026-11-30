-- | Report library documentation marker.
module Report (report) where

import Shapes (Shape (..))
import Shapes.Area (area)

report :: String
report = "total area: " ++ show (sum (map area [Square 2, Rectangle 3 4]))
