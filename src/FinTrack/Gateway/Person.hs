-- | Finds out who makes a request, and whose data they use.
module FinTrack.Gateway.Person
  ( -- * Who is asking
    Person (..)
  , Mode (..)
  , Unknown (..)
  , identify
  , emailHeader

    -- * Families
  , Families
  , noFamilies
  , join

    -- * Settings
  , modeSetting
  , familiesSetting
  )
where

import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.Char (isDigit)
import Data.Foldable (foldlM)
import Data.IP (IP)
import Data.List (nub)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.Encoding (decodeUtf8Lenient, encodeUtf8)
import Data.UUID.Types (UUID)
import Data.UUID.Types qualified as Uuid
import Data.UUID.V5 qualified as Uuid
import FinTrack.Service.Http.Combinators (Owner (..))
import FinTrack.Service.Settings (Reader)
import Network.HTTP.Types (HeaderName)
import Network.Wai (Request (..))
import Text.Read (readMaybe)

-- | Who makes a request.
data Person = Person
  { owner :: Owner
  -- ^ always the same, and tells nothing about the person
  , email :: Text
  -- ^ empty when nobody signs in; it never goes to the log
  , isShared :: Bool
  -- ^ other people use the same data
  }
  deriving stock (Eq, Show)

-- | How to know who is asking.
data Mode
  = -- | The login proxy in front of the gateway tells it.
    BehindProxy
  | -- | There is only one person, who never signs in. It is only for a gateway that no
    -- other machine reaches.
    Single
  deriving stock (Eq, Show)

-- | Why nobody is behind a request.
data Unknown
  = -- | The login proxy did not tell who is asking.
    NotSignedIn
  | -- | The request came by a name that is not of this machine.
    AnotherHost
  deriving stock (Eq, Show)

-- | Carries the address that the login proxy verified. Only that proxy may reach the
-- gateway: the header is trusted as it comes.
emailHeader :: HeaderName
emailHeader = "X-Forwarded-Email"

-- | Finds out who makes a request.
identify :: Mode -> Request -> Either Unknown Person
identify mode request = case mode of
  Single
    | maybe False isThisMachine (requestHeaderHost request) -> Right (personOf onlyPerson "")
    | otherwise -> Left AnotherHost
  BehindProxy -> case [value | (name, value) <- requestHeaders request, name == emailHeader] of
    -- A second address means that someone else wrote the header too.
    [value] | Just email <- parseEmail (decodeUtf8Lenient value) -> Right (personOf email email)
    _ -> Left NotSignedIn
 where
  -- It is never equal to an address, which always has an @.
  onlyPerson = "local"
  personOf name email = Person{owner = ownerOf name, email, isShared = False}

-- | Refuses names that anyone can register. A site may point its own name at this machine,
-- and the browser of the person would then let that site read every answer. Nobody can do
-- the same with an address or with localhost.
isThisMachine :: ByteString -> Bool
isThisMachine header = any isLocal [host, withoutPort host]
 where
  host = Text.toLower (decodeUtf8Lenient header)
  isLocal name = isAddress name || isLocalName (Text.dropWhileEnd (== '.') name)
  isAddress = isJust . readMaybe @IP . Text.unpack . Text.dropAround (`elem` ['[', ']'])
  isLocalName name = name == "localhost" || ".localhost" `Text.isSuffixOf` name

withoutPort :: Text -> Text
withoutPort host = case Text.breakOnEnd ":" host of
  (name, port) | not (Text.null name), Text.all isDigit port -> Text.dropEnd 1 name
  _ -> host

-- | Gives an address in the only form that this module compares.
parseEmail :: Text -> Maybe Text
parseEmail text
  | Text.any (== '@') email && not (Text.any (`elem` [',', ' ']) email) = Just email
  | otherwise = Nothing
 where
  email = Text.toLower (Text.strip text)

ownerOf :: Text -> Owner
ownerOf = Owner . Uuid.generateNamed platform . Bytes.unpack . encodeUtf8

-- | The namespace of the owners. Changing it would separate every person from their data.
platform :: UUID
platform = Uuid.fromWords64 0x5d0c1b1e6c0f5f0a 0x9f536a0f4c1de7a2

-- | Who uses the data of someone else: the address of each person, and of the holder. Only
-- who runs the platform decides it, so no request can enter a family.
newtype Families = Families (Map Text Text)
  deriving stock (Show)

-- | Everybody uses their own data.
noFamilies :: Families
noFamilies = Families Map.empty

-- | Gives a person the data of their family, when they have one.
join :: Families -> Person -> Person
join (Families holders) person = case Map.lookup person.email holders of
  Just holder -> person{owner = ownerOf holder, isShared = True}
  Nothing -> person

-- | Reads the code of a mode.
modeSetting :: Reader Mode
modeSetting = \case
  "proxy" -> Right BehindProxy
  "single" -> Right Single
  _ -> Left "proxy or single"

-- | Reads one family in each line, with the addresses separated by commas or spaces. The
-- first one is the holder. What is wrong never repeats an address: settings that fail end
-- up in the log.
familiesSetting :: Reader Families
familiesSetting text = Families <$> foldlM addFamily Map.empty (zip [1 ..] (Text.lines text))
 where
  addFamily holders (number, line) = case addressesOf line of
    [] -> Right holders
    addresses
      | Just members@(holder : _ : _) <- traverse parseEmail addresses
      , nub members == members
      , all (\member -> isNothing (Map.lookup member holders)) members ->
          Right (holders <> Map.fromList [(member, holder) | member <- members])
      | otherwise -> Left (expected number)
  addressesOf = filter (not . Text.null) . Text.split (`elem` [',', ' ', '\t', '\r'])
  expected number =
    "one family in each line, with two or more addresses that are in no other: see line "
      <> Text.show (number :: Int)
