module FinTrack.Gateway.Backup.ContentTest (tests) where

import Data.Aeson (Value (..), decodeStrict, encode, object, toJSON)
import Data.Aeson.Key qualified as Key
import Data.Bifunctor (first)
import Data.ByteString qualified as Bytes
import Data.ByteString.Lazy qualified as LazyBytes
import Data.Foldable (for_)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust)
import Data.Text (Text)
import FinTrack.Gateway.Backup.Content
import Hedgehog (Gen, Property, forAll, property, (===))
import Hedgehog.Gen qualified as Gen
import Hedgehog.Range qualified as Range
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase, (@?=))
import Test.Tasty.Hedgehog (testProperty)

tests :: TestTree
tests =
  testGroup
    "content"
    [ testProperty "the parts of an object are what a reader of JSON finds" sameAsReader
    , testProperty "an object that was cut is refused" refusesCuts
    , testCase "spaces are allowed where JSON allows them" $
        membersOf " { \"a\" : [ 1 , 2 ] ,\n\t\"b\" : null } \r\n"
          @?= Just [("a", "[ 1 , 2 ]"), ("b", "null")]
    , testCase "a name may be written with escapes" $
        membersOf "{\"\\u0061\\\"\":1}" @?= Just [("a\"", "1")]
    , testCase "an object without members" $ membersOf " { } " @?= Just []
    , testCase "anything else has no members"
        $ for_
          [ ""
          , "{"
          , "[]"
          , "1"
          , "\"a\""
          , "{\"a\"}"
          , "{\"a\":}"
          , "{\"a\":1,}"
          , "{a:1}"
          , "{\"a\":1}x"
          , "{\"a\":\"\\\"}"
          ]
        $ \text ->
          (text, membersOf text) @?= (text, Nothing)
    , testCase "a content is an object with something in it"
        $ for_
          [ ("{\"a\":1}", True)
          , (" {\"a\":1} ", True)
          , ("{}", False)
          , ("{ }", False)
          , ("[1]", False)
          , ("{\"a\":1", False)
          , ("{\"a\":1}}", False)
          ]
        $ \(text, isAccepted) ->
          (text, isJust (fromBytes text)) @?= (text, isAccepted)
    ]

sameAsReader :: Property
sameAsReader = property $ do
  members <- forAll genMembers
  let found = membersOf (written members)
  (traverse . traverse) decodeStrict (fromMaybe [] found) === Just (Map.toList members)

refusesCuts :: Property
refusesCuts = property $ do
  members <- forAll genMembers
  let text = written members
  size <- forAll (Gen.int (Range.linear 0 (Bytes.length text - 1)))
  membersOf (Bytes.take size text) === Nothing
  (bytesOf <$> fromBytes (Bytes.take size text)) === Nothing

-- | The members in the order of a map, as the reader gives them back.
written :: Map Text Value -> Bytes.ByteString
written members =
  LazyBytes.toStrict ("{" <> LazyBytes.intercalate "," (map member (Map.toList members)) <> "}")
 where
  member (name, value) = encode name <> ":" <> encode value

genMembers :: Gen (Map Text Value)
genMembers = Gen.map (Range.linear 0 6) ((,) <$> genText <*> genValue)

genValue :: Gen Value
genValue =
  Gen.recursive
    Gen.choice
    [ pure Null
    , Bool <$> Gen.bool
    , Number . fromIntegral <$> Gen.int (Range.linearFrom 0 (-1_000_000) 1_000_000)
    , String <$> genText
    ]
    [ toJSON <$> Gen.list (Range.linear 0 4) genValue
    , object . map (first Key.fromText)
        <$> Gen.list (Range.linear 0 4) ((,) <$> genText <*> genValue)
    ]

-- | Texts with what could be taken for the end of something.
genText :: Gen Text
genText =
  Gen.text
    (Range.linear 0 8)
    (Gen.choice [Gen.element ['"', '\\', '{', '}', '[', ']', ',', ':', ' ', '\n', '/'], Gen.unicode])
