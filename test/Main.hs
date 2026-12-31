-- | Checks who may pass, where each request goes, and that a backup changes everything or
-- nothing.
module Main (main) where

import FinTrack.Gateway.Backup.ContentTest qualified
import FinTrack.Gateway.BackupTest qualified
import FinTrack.Gateway.DoorTest qualified
import FinTrack.Gateway.EdnTest qualified
import FinTrack.Gateway.LegacyTest qualified
import FinTrack.Gateway.PersonTest qualified
import Test.Tasty (defaultMain, testGroup)

main :: IO ()
main =
  defaultMain $
    testGroup
      "fintrack-gateway"
      [ FinTrack.Gateway.PersonTest.tests
      , FinTrack.Gateway.EdnTest.tests
      , FinTrack.Gateway.LegacyTest.tests
      , FinTrack.Gateway.Backup.ContentTest.tests
      , FinTrack.Gateway.BackupTest.tests
      , FinTrack.Gateway.DoorTest.tests
      ]
