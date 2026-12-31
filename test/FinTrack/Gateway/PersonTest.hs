module FinTrack.Gateway.PersonTest (tests) where

import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as Bytes
import Data.Either (isRight)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.UUID.Types qualified as Uuid
import FinTrack.Gateway.Person
import FinTrack.Service.Http.Combinators (Owner (..))
import Network.Wai (Request (..), defaultRequest)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?=))

tests :: TestTree
tests =
  testGroup
    "person"
    [ testCase "an owner never changes" $
        fmap ownerText (signedIn "ana@example.com") @?= Right "3de17e8e-dd97-5d2d-aa21-59772e9ca819"
    , testCase "an address is the same in any letters" $
        signedIn " Ana@Example.com " @?= signedIn "ana@example.com"
    , testCase "each address has its own data" $
        assertBool
          "different"
          (fmap (.owner) (signedIn "ana@example.com") /= fmap (.owner) (signedIn "bia@example.com"))
    , testGroup
        "the login proxy did not tell who it is"
        [ testCase name (identify BehindProxy (withEmails emails) @?= Left NotSignedIn)
        | (name, emails) <-
            [ ("absent", [])
            , ("empty", [""])
            , ("not an address", ["local"])
            , ("two headers", ["ana@example.com", "bia@example.com"])
            , ("two addresses in one header", ["ana@example.com, bia@example.com"])
            ]
        ]
    , testCase "who never signs in has no address" $ do
        let person = identify Single (withEmails ["ana@example.com"]){requestHeaderHost = Just "localhost"}
        fmap (.email) person @?= Right ""
        assertBool "different" (fmap (.owner) person /= fmap (.owner) (signedIn "ana@example.com"))
    , testGroup
        "without a login, names of this machine"
        [ testCase (Bytes.unpack host) (assertBool "accepted" (isRight (from (Just host))))
        | host <-
            [ "localhost"
            , "LOCALHOST:8000"
            , "localhost.:8000"
            , "fintrack.localhost"
            , "127.0.0.1:8000"
            , "[::1]:8000"
            , "::1"
            ]
        ]
    , testGroup
        "without a login, other names"
        [ testCase (show host) (from host @?= Left AnotherHost)
        | host <-
            Nothing
              : map
                Just
                [ "evil.example"
                , "evil.example:8000"
                , "localhost.evil.example"
                , "evillocalhost"
                , "127.0.0.1.evil.example"
                , ""
                ]
        ]
    , familyTests
    ]
 where
  from host = identify Single defaultRequest{requestHeaderHost = host}

familyTests :: TestTree
familyTests =
  testGroup
    "family"
    [ testCase "everybody uses the data of the holder" $ do
        families <-
          familiesOf
            "Ana@example.com, bia@example.com\r\n\n caio@example.com davi@example.com eva@example.com\n"
        let ownerIn address = ownerText . join families <$> signedIn address
        ownerIn "ana@example.com" @?= ownerAlone "ana@example.com"
        ownerIn "BIA@example.com" @?= ownerAlone "ana@example.com"
        ownerIn "eva@example.com" @?= ownerAlone "caio@example.com"
        ownerIn "fabio@example.com" @?= ownerAlone "fabio@example.com"
    , testCase "who is in a family keeps their address, and knows that it is shared" $ do
        families <- familiesOf "ana@example.com,bia@example.com"
        let bia = signedIn "bia@example.com"
        fmap ((.email) . join families) bia @?= Right "bia@example.com"
        fmap ((.isShared) . join families) bia @?= Right True
        fmap (join noFamilies) bia @?= bia
    , testGroup
        "what is wrong never repeats an address"
        [ testCase name $ case familiesSetting text of
            Right _ -> assertFailure "it was accepted"
            Left problem -> do
              assertBool "the line" (("line " <> line) `Text.isSuffixOf` problem)
              assertBool "no address" (not (Text.any (== '@') problem || "ana" `Text.isInfixOf` problem))
        | (name, text, line) <-
            [ ("alone", "ana@example.com", "1")
            , ("not an address", "ana@example.com,bia", "1")
            , ("an invalid holder", "ana,bia@example.com", "1")
            , ("repeated", "ana@example.com,ANA@example.com", "1")
            , ("in two families", "ana@example.com,bia@example.com\ncaio@example.com,bia@example.com", "2")
            ]
        ]
    ]
 where
  ownerAlone = fmap ownerText . signedIn
  familiesOf = either (assertFailure . Text.unpack) pure . familiesSetting

signedIn :: ByteString -> Either Unknown Person
signedIn email = identify BehindProxy (withEmails [email])

withEmails :: [ByteString] -> Request
withEmails emails = defaultRequest{requestHeaders = [(emailHeader, email) | email <- emails]}

ownerText :: Person -> Text
ownerText person = Uuid.toText identifier
 where
  Owner identifier = person.owner
