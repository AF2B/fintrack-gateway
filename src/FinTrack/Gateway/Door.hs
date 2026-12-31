-- | The way in: decides whether a request may pass, who makes it and what answers it.
module FinTrack.Gateway.Door
  ( Door (..)
  , Services (..)
  , door
  )
where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as Bytes
import Data.Char (toLower)
import Data.List (find)
import Data.Maybe (isJust)
import Data.Proxy (Proxy (..))
import Data.Text (Text)
import FinTrack.Gateway.Forward (Forwarder, forward)
import FinTrack.Gateway.Own (Dependencies, OwnApi, own)
import FinTrack.Gateway.Person (Families, Mode, Person, Unknown (..), identify, join)
import FinTrack.Service.Http (Health, Service, answering, health, refusing, surrounded)
import FinTrack.Service.Http.Routes (patternOf, routes)
import FinTrack.Service.Problem (Problem (..), unauthenticated)
import Network.HTTP.Types (HeaderName, methodGet, methodHead, methodOptions)
import Network.Wai (Application, Middleware, Request (..), mapResponseHeaders)

-- | What the way in needs.
data Door = Door
  { mode :: Mode
  , families :: Families
  , services :: Services
  , forwarder :: Forwarder
  , dependencies :: Dependencies
  }

-- | Where each service answers.
data Services = Services
  { ledger :: Text
  , goals :: Text
  , reporting :: Text
  , coupons :: Text
  }

-- | What answers a request.
data Destination
  = -- | a service, with the name of the route for the metrics
    Upstream Text Text
  | -- | the gateway, for who is signed in
    Own
  | -- | the gateway, for anyone
    Open

-- | Answers every request of the platform.
door :: Service -> Door -> Application
door service way = surrounded service patternFor . refuseOtherSites $ \request ->
  case destinationOf way.services (pathInfo request) of
    Upstream _ address -> signedIn (forward way.forwarder address) request
    Own -> signedIn (answering service (Proxy @OwnApi) . own way.dependencies) request
    Open -> answering service (Proxy @Health) (health Nothing) request
 where
  signedIn = whenSignedIn way.mode way.families
  patternFor method path = case destinationOf way.services path of
    Upstream name _ -> Just name
    Own -> patternOf (routes (Proxy @OwnApi)) method path
    Open -> patternOf (routes (Proxy @Health)) method path

destinationOf :: Services -> [Text] -> Destination
destinationOf services = \case
  first : _
    | first `elem` ["session", "backup"] -> Own
    | Just (_, address) <- find ((first `elem`) . fst) known -> Upstream ("/" <> first) address
  _ -> Open
 where
  known =
    [
      (
        [ "months"
        , "transactions"
        , "transfers"
        , "accounts"
        , "categories"
        , "installment-plans"
        , "recurring"
        , "archives"
        ]
      , services.ledger
      )
    , (["goals", "budgets"], services.goals)
    , (["reports"], services.reporting)
    , (["coupons"], services.coupons)
    ]

-- | Refuses a request from nobody, and gives the others the data of their family.
whenSignedIn :: Mode -> Families -> (Person -> Application) -> Application
whenSignedIn mode families next request respond = case identify mode request of
  Left NotSignedIn -> refusing unauthenticated request respond
  Left AnotherHost -> refusing unknownHost request respond
  Right person -> next (join families person) request (respond . withoutStore)
 where
  unknownHost = Problem 403 "unknown_host" "The site only answers to localhost"
  withoutStore = mapResponseHeaders $ \headers ->
    if any ((== "Cache-Control") . fst) headers
      then headers
      else ("Cache-Control", "no-store") : headers

-- | Stops another site from acting with the session of a person that visits it. Reading is
-- safe: no other site sees the answer.
refuseOtherSites :: Middleware
refuseOtherSites next request
  | isReading || isSameSite = next request
  | otherwise = refusing crossOrigin request
 where
  crossOrigin = Problem 403 "cross_origin" "The request comes from another site"
  isReading = requestMethod request `elem` [methodGet, methodHead, methodOptions]
  -- An old browser only sends the origin, and a program sends neither.
  isSameSite = case header "Sec-Fetch-Site" of
    Just site -> site `elem` ["same-origin", "none"]
    Nothing -> maybe True isThisSite (header "Origin")
  isThisSite origin = isJust host && fmap lower host == Just (lower (afterScheme origin))
  host = requestHeaderHost request
  header :: HeaderName -> Maybe ByteString
  header name = lookup name (requestHeaders request)
  lower = Bytes.map toLower
  afterScheme = Bytes.drop (Bytes.length "://") . snd . Bytes.breakSubstring "://"
