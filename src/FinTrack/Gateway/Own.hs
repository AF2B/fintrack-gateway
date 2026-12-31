-- | What the gateway answers by itself: who is signed in, and the backup of everything.
module FinTrack.Gateway.Own
  ( OwnApi
  , Dependencies (..)
  , own
  , serviceUnavailable
  )
where

import Control.Monad.IO.Class (liftIO)
import Data.Aeson (ToJSON (..), object, (.=))
import Data.ByteString (ByteString)
import Data.Text (Text)
import FinTrack.Calendar (Date)
import FinTrack.Calendar qualified as Calendar
import FinTrack.Gateway.Backup (Backup (..), Keeper)
import FinTrack.Gateway.Backup qualified as Backup
import FinTrack.Gateway.Backup.Content qualified as Content
import FinTrack.Gateway.Legacy (Converted (..), Rejection (..))
import FinTrack.Gateway.Legacy qualified as Legacy
import FinTrack.Gateway.Person (Person (..))
import FinTrack.Service.Http.Action (Action)
import FinTrack.Service.Http.Action qualified as Action
import FinTrack.Service.Http.Combinators (FileBody, Owner)
import FinTrack.Service.Http.File (File (..), Purpose (..), SendFile)
import FinTrack.Service.Identifier qualified as Identifier
import FinTrack.Service.Problem (Problem (..), failure, invalidFields)
import GHC.Generics (Generic)
import Servant.API
import Servant.Server.Generic (AsServerT)

-- | The routes that no other service answers.
type OwnApi = NamedRoutes OwnRoutes

-- | The routes that no other service answers. Whatever was exported must come back, and
-- the receipts alone may take 27 MB.
data OwnRoutes mode = OwnRoutes
  { session :: mode :- "session" :> Get '[JSON] Session
  , export :: mode :- "backup" :> SendFile
  , restore :: mode :- "backup" :> FileBody 64 :> Put '[JSON] Restored
  }
  deriving stock (Generic)

-- | What the web application learns about the person.
data Session = Session
  { email :: Text
  , isShared :: Bool
  }

instance ToJSON Session where
  toJSON session = object ["email" .= session.email, "shared" .= session.isShared]

-- | What happened to a file.
newtype Restored = Restored
  { skippedDrafts :: Int
  -- ^ rows of an old file that never had an amount
  }

instance ToJSON Restored where
  toJSON restored = object ["skipped_drafts" .= restored.skippedDrafts]

-- | What the routes need.
data Dependencies = Dependencies
  { ledger :: Owner -> Keeper
  , goals :: Owner -> Keeper
  , today :: IO Date
  -- ^ the day where the people live
  }

-- | Answers the routes for a person.
own :: Dependencies -> Person -> OwnRoutes (AsServerT Action)
own dependencies person =
  OwnRoutes
    { session = pure Session{email = person.email, isShared = person.isShared}
    , export = do
        backup <- Backup.export ledger goals
        today <- liftIO dependencies.today
        pure
          File
            { name = "fintrack-backup-" <> Calendar.renderDate today <> ".json"
            , mediaType = "application/json"
            , purpose = Download
            , content = Backup.render today backup
            }
    , restore = \content -> do
        (backup, skippedDrafts) <- liftIO dependencies.today >>= readBackup content
        Restored{skippedDrafts} <$ Backup.restore ledger goals backup
    }
 where
  ledger = dependencies.ledger person.owner
  goals = dependencies.goals person.owner

-- | Reads a file of the platform, or of an application before it, and tells how many
-- drafts stay behind.
readBackup :: ByteString -> Date -> Action (Backup, Int)
readBackup content today = case Backup.parse content of
  Just backup -> pure (backup, 0)
  Nothing -> do
    seed <- liftIO Identifier.new
    converted <- Legacy.convert seed today content `Action.orRefuse` explain
    pure
      ( Backup{ledger = Content.fromValue converted.ledger, goals = Content.fromValue converted.goals}
      , converted.skipped
      )
 where
  explain = \case
    NotLegacy -> failure unreadableBackup
    InvalidRows places -> invalidFields places
  unreadableBackup = Problem 400 "unreadable_backup" "The file is not a backup this version can read"

-- | A service behind the gateway failed.
serviceUnavailable :: Problem
serviceUnavailable = Problem 502 "service_unavailable" "A service does not answer"
