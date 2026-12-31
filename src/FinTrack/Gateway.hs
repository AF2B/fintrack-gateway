-- | The front door of the platform: it finds out who is asking and sends the request to the
-- service that answers it. It keeps nothing.
module FinTrack.Gateway
  ( program
  , programInside
  )
where

import Data.Text (Text)
import FinTrack.Gateway.Backup (keeper)
import FinTrack.Gateway.Door (Door (..), Services (..), door)
import FinTrack.Gateway.Forward (newForwarder)
import FinTrack.Gateway.Own (Dependencies (..), serviceUnavailable)
import FinTrack.Gateway.Person (Families, Mode, familiesSetting, modeSetting)
import FinTrack.Service (Common (..), commonSettings, start, today)
import FinTrack.Service.Client qualified as Client
import FinTrack.Service.Http (Service (..))
import FinTrack.Service.Program (Program (..), serve)
import FinTrack.Service.Settings (Settings)
import FinTrack.Service.Settings qualified as Settings
import Network.Wai (Middleware)

-- | The service as a program.
program
  :: Text
  -- ^ the version
  -> Program
program = programInside id

-- | The service inside of something that answers a part of the requests, such as the site.
programInside
  :: Middleware
  -> Text
  -- ^ the version
  -> Program
programInside surroundings version =
  Program
    { name = "gateway"
    , summary = "The front door of the platform"
    , commands = [serve (answerRequests surroundings version)]
    }

data GatewaySettings = GatewaySettings
  { common :: Common
  , mode :: Mode
  , families :: Families
  , services :: Services
  }

settings :: Settings GatewaySettings
settings =
  GatewaySettings
    <$> commonSettings ":8080" "127.0.0.1:9090"
    <*> Settings.withDefault "IDENTITY_MODE" "proxy" modeSetting
    <*> Settings.withDefault "FAMILIES" "" familiesSetting
    <*> servicesSettings

servicesSettings :: Settings Services
servicesSettings =
  Services
    <$> Settings.withDefault "LEDGER_URL" "http://127.0.0.1:8081" Settings.url
    <*> Settings.withDefault "GOALS_URL" "http://127.0.0.1:8082" Settings.url
    <*> Settings.withDefault "REPORTING_URL" "http://127.0.0.1:8083" Settings.url
    <*> Settings.withDefault "COUPONS_URL" "http://127.0.0.1:8084" Settings.url

answerRequests :: Middleware -> Text -> IO ()
answerRequests surroundings version = do
  chosen <- Settings.load settings
  ledger <- Client.new backupSeconds chosen.services.ledger serviceUnavailable
  goals <- Client.new backupSeconds chosen.services.goals serviceUnavailable
  start version timeLimit chosen.common $ \service -> do
    forwarder <- newForwarder service.logger
    pure . surroundings . door service $
      Door
        { mode = chosen.mode
        , families = chosen.families
        , services = chosen.services
        , forwarder
        , dependencies =
            Dependencies
              { ledger = keeper "ledger" ledger
              , goals = keeper "goals" goals
              , today = today chosen.common.zone
              }
        }
 where
  backupSeconds = 15
  -- A restore makes five requests, one after the other.
  timeLimit = 80
