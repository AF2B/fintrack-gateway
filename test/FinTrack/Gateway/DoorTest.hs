module FinTrack.Gateway.DoorTest (tests) where

import Control.Monad (forM_, void)
import Data.Aeson (Value (..), object, (.=))
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.ByteString.Lazy (LazyByteString)
import Data.ByteString.Lazy qualified as LazyBytes
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe, isNothing)
import Data.Text (Text)
import Data.Text qualified as Text
import FinTrack.Calendar qualified as Calendar
import FinTrack.Gateway.Backup (keeper)
import FinTrack.Gateway.Door
import FinTrack.Gateway.Forward (newForwarder)
import FinTrack.Gateway.Own (Dependencies (..), serviceUnavailable)
import FinTrack.Gateway.Person (Families, Mode (..), emailHeader, familiesSetting, noFamilies)
import FinTrack.Service.Client qualified as Client
import FinTrack.Service.Http (Service (..))
import FinTrack.Service.Http.Combinators (ownerHeader, requestIdHeader)
import FinTrack.Service.Log qualified as Log
import FinTrack.Service.Metrics qualified as Metrics
import FinTrack.Service.Testing
import Network.HTTP.Types (Method, RequestHeaders, status200, status204, status418, status422)
import Network.Wai
import Network.Wai.Handler.Warp (testWithApplication)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (Assertion, assertBool, assertFailure, testCase, (@?=))

tests :: TestTree
tests =
  testGroup
    "requests"
    [ testCase "each path reaches its service" eachPath
    , testCase "a service learns the owner and nothing else" onlyTheOwner
    , testCase "a service receives the same address and body" $ withGateway echoing $ \gateway -> do
        reply <- asking gateway "PUT" "/accounts/a%2Fb?x=%7C&y" "the body"
        reply.body @?= "PUT /accounts/a%2Fb?x=%7C&y the body"
    , testCase "nobody is signed in" $ withGateway echoing $ \gateway ->
        forM_ ["/session", "/backup", "/transactions", "/goals"] $ \path -> do
          answer <- codeOf (get gateway path)
          answer @?= (401, Just "unauthenticated")
    , testCase "the health is for anyone, and other paths name nothing" $ withGateway echoing $ \gateway -> do
        expect 204 (get gateway "/healthz")
        expect 204 (get gateway "/readyz")
        answer <- codeOf (get gateway "/nope")
        answer @?= (404, Just "not_found")
    , testCase "who is signed in" $ withGateway echoing (`hasSession` False)
    , testCase "a family shares the owner" familyShares
    , testCase "a service that does not answer" $ do
        gateway <- gatewayTo BehindProxy noFamilies "http://127.0.0.1:1"
        reply <- asking gateway "GET" "/goals" ""
        reply.status @?= 502
        assertBool "a stable code" ("service_unavailable" `isIn` reply.body)
        assertBool "no address" (not ("127.0.0.1" `isIn` reply.body))
    , otherSites
    , testCase "without a login, another name of this machine cannot read" $
        withGatewayOf Single noFamilies echoing $ \gateway -> do
          expect 200 (get (through (named "localhost:8000") gateway) "/session")
          answer <- codeOf (get (through (named "evil.example:8000") gateway) "/session")
          answer @?= (403, Just "unknown_host")
    , testCase "a file has a limit, told before or found on the way" $ withGateway echoing $ \gateway -> do
        let large = LazyBytes.replicate (32 * 1024 * 1024 + 1) 32
        told <- codeOf (asking gateway "POST" "/archives" large)
        told @?= (413, Just "too_large")
        found <- codeOf (asking (through withoutLength gateway) "POST" "/archives" large)
        found @?= (413, Just "too_large")
    , testCase "a body without a size arrives whole" $ withGateway echoing $ \gateway -> do
        reply <- asking (through withoutLength gateway) "POST" "/archives" "the body"
        reply.body @?= "POST /archives the body"
    , backups
    ]

eachPath :: Assertion
eachPath =
  serving "ledger" $ \ledger -> serving "goals" $ \goals -> serving "reporting" $ \reporting -> serving "coupons" $ \coupons -> do
    gateway <- gatewayWith BehindProxy noFamilies Services{ledger, goals, reporting, coupons}
    forM_ paths $ \(path, name) -> do
      reply <- asking gateway "GET" path ""
      (reply.status, reply.body) @?= (418, name)
      [value | ("Cache-Control", value) <- reply.headers] @?= ["no-store"]
      let identifiers = [value | (header, value) <- reply.headers, header == requestIdHeader]
      length identifiers @?= 1
      assertBool "the identifier is the one of the gateway" (identifiers /= ["from the service"])
 where
  serving name check = testWithApplication (pure (answer name)) (check . local)
  answer name _ respond = respond (responseLBS status418 [(requestIdHeader, "from the service")] name)
  paths =
    [ ("/transactions?month=2026-04", "ledger")
    , ("/months/2026-04/close", "ledger")
    , ("/archives", "ledger")
    , ("/accounts/1", "ledger")
    , ("/transfers", "ledger")
    , ("/goals", "goals")
    , ("/budgets/2026-04/outro", "goals")
    , ("/reports/2026-04", "reporting")
    , ("/coupons/link", "coupons")
    ]

onlyTheOwner :: Assertion
onlyTheOwner = do
  seen <- newIORef []
  let recording request respond = do
        writeIORef seen (requestHeaders request)
        respond (responseLBS status200 [] "")
  withGateway recording $ \gateway -> do
    reply <- send gateway "GET" "/transactions?month=2026-04" (signedIn <> forged) ""
    received <- readIORef seen
    [value | (name, value) <- received, name == ownerHeader]
      @?= ["3de17e8e-dd97-5d2d-aa21-59772e9ca819"]
    lookup "Idempotency-Key" received @?= Just "k"
    forM_ ["Cookie", "Authorization", emailHeader, "X-Forwarded-For"] $ \name ->
      assertBool (show name) (isNothing (lookup name received))
    lookup requestIdHeader received @?= lookup requestIdHeader reply.headers
 where
  forged =
    [ (ownerHeader, "0199a1b2-0000-7000-8000-000000000001")
    , ("Cookie", "session=x")
    , ("Authorization", "Bearer x")
    , ("X-Forwarded-For", "10.0.0.1")
    , ("Connection", "X-Owner-ID")
    , ("Idempotency-Key", "k")
    ]

familyShares :: Assertion
familyShares = do
  families <-
    either (assertFailure . Text.unpack) pure (familiesSetting "holder@example.com,ana@example.com")
  withGatewayOf BehindProxy families tellingOwner $ \gateway -> do
    member <- asking gateway "GET" "/transactions" ""
    holder <- send gateway "GET" "/transactions" [(emailHeader, "holder@example.com")] ""
    member.body @?= holder.body
    hasSession gateway True
 where
  tellingOwner request respond =
    respond
      ( responseLBS
          status200
          []
          (LazyBytes.fromStrict (fromMaybe "" (lookup ownerHeader (requestHeaders request))))
      )

otherSites :: TestTree
otherSites =
  testGroup
    "another site cannot act"
    [ testCase name $ withGateway echoing $ \gateway ->
        expect
          status
          (send (through (named "money.example") gateway) method "/transactions" (headers <> signedIn) "")
    | (name, method, headers, status) <-
        [ ("another site", "POST", [("Sec-Fetch-Site", "cross-site")], 403)
        , ("a neighbor", "DELETE", [("Sec-Fetch-Site", "same-site")], 403)
        , ("the application", "POST", [("Sec-Fetch-Site", "same-origin")], 200)
        , ("the person", "POST", [("Sec-Fetch-Site", "none")], 200)
        , ("reading", "GET", [("Sec-Fetch-Site", "cross-site")], 200)
        , ("an old browser in another site", "POST", [("Origin", "https://evil.example")], 403)
        , ("an old browser in the application", "POST", [("Origin", "https://Money.example")], 200)
        , ("a hidden origin", "POST", [("Origin", "null")], 403)
        , ("a program", "POST", [], 200)
        ]
    ]

backups :: TestTree
backups =
  testGroup
    "backup"
    [ testCase "the export is a file" $ withGateway keeping $ \gateway -> do
        reply <- asking gateway "GET" "/backup" ""
        lookup "Content-Disposition" reply.headers
          @?= Just "attachment; filename=\"fintrack-backup-2026-04-15.json\""
        content <- jsonOf (pure reply) :: IO Value
        content ./ "ledger.a" @?= Number 1
        content ./ "exported_on" @?= String "2026-04-15"
    , testCase "a part that is cut never becomes a file" $
        withGateway (always status200 "{\"a\":[1,2") $ \gateway ->
          expect 502 (asking gateway "GET" "/backup" "")
    , testCase "a file of the platform" $ restoring keeping platformFile 200 "{\"skipped_drafts\":0}"
    , testCase "a file of an old application" $ restoring keeping oldFile 200 "{\"skipped_drafts\":1}"
    , testCase "any other file" $ restoring keeping "{}" 400 "unreadable_backup"
    , testCase "a service that refuses it names what is wrong" $
        restoring (always status422 "{\"fields\":[\"archives[0]\"]}") platformFile 422 "ledger.archives[0]"
    , testCase "a service that refuses it without a reason" $
        restoring (always status422 "") platformFile 422 "[\"ledger\"]"
    , testCase "a service that breaks" $
        restoring (always status418 "") platformFile 502 "service_unavailable"
    , testCase "whatever was exported fits" $ withGateway keeping $ \gateway -> do
        let sized megabytes = platformFile <> LazyBytes.replicate (megabytes * 1024 * 1024) 32
        expect 200 (asking gateway "PUT" "/backup" (sized 33))
        expect 413 (asking gateway "PUT" "/backup" (sized 64))
    ]
 where
  restoring service file status text = withGateway service $ \gateway -> do
    reply <- asking gateway "PUT" "/backup" file
    reply.status @?= status
    assertBool (show reply.body) (text `isIn` reply.body)
  platformFile =
    "{\"format\":\"fintrack-backup\",\"version\":2,\"exported_on\":\"2026-04-15\",\"ledger\":{\"a\":1},\"goals\":{\"b\":2}}"
  oldFile =
    "{\"schemaVersion\":1,\"lancamentos\":[{\"valor\":0,\"data\":\"2026-04-01\",\"tipo\":\"saida\"}],\"historicoArquivos\":[],\"orcamentosPorMes\":{},\"recorrentesTemplates\":[],\"customCategorias\":[],\"metas\":[]}"
  keeping request
    | requestMethod request == "GET" = always status200 "{\"a\":1}" request
    | otherwise = always status204 "" request
  always status content request respond = do
    void (strictRequestBody request)
    respond (responseLBS status [] content)

withGateway :: Application -> (Person -> Assertion) -> Assertion
withGateway = withGatewayOf BehindProxy noFamilies

-- | Runs a scenario against a gateway whose every service is the same program.
withGatewayOf :: Mode -> Families -> Application -> (Person -> Assertion) -> Assertion
withGatewayOf mode families service scenario =
  testWithApplication (pure service) $ \port -> gatewayTo mode families (local port) >>= scenario

gatewayTo :: Mode -> Families -> Text -> IO Person
gatewayTo mode families address =
  gatewayWith
    mode
    families
    Services{ledger = address, goals = address, reporting = address, coupons = address}

gatewayWith :: Mode -> Families -> Services -> IO Person
gatewayWith mode families services = do
  metrics <- Metrics.new
  forwarder <- newForwarder Log.silent
  ledger <- Client.new timeLimit services.ledger serviceUnavailable
  goals <- Client.new timeLimit services.goals serviceUnavailable
  let dependencies = Dependencies{ledger = keeper "ledger" ledger, goals = keeper "goals" goals, today}
  newPerson
    ( door
        Service{logger = Log.silent, metrics, timeLimit}
        Door{mode, families, services, forwarder, dependencies}
    )
 where
  timeLimit = 10
  today = maybe (assertFailure "a date of the tests") pure (Calendar.parseDate "2026-04-15")

local :: Int -> Text
local port = "http://127.0.0.1:" <> Text.show port

-- | Asks as somebody who is signed in.
asking :: Person -> Method -> Text -> LazyByteString -> IO Reply
asking gateway method path = send gateway method path signedIn

signedIn :: RequestHeaders
signedIn = [(emailHeader, "ana@example.com")]

hasSession :: Person -> Bool -> Assertion
hasSession gateway isShared = do
  session <- jsonOf (asking gateway "GET" "/session" "")
  session @?= object ["email" .= String "ana@example.com", "shared" .= isShared]

-- | Answers with what it received.
echoing :: Application
echoing request respond = do
  body <- strictRequestBody request
  let line = requestMethod request <> " " <> rawPathInfo request <> rawQueryString request <> " "
  respond (responseLBS status200 [] (LazyBytes.fromStrict line <> body))

-- | Changes each request before the gateway sees it.
through :: Middleware -> Person -> Person
through change gateway = gateway{application = change gateway.application}

-- | Asks by a name of the machine.
named :: ByteString -> Middleware
named host next request = next request{requestHeaderHost = Just host}

-- | Sends a body without telling its size.
withoutLength :: Middleware
withoutLength next request = next request{requestBodyLength = ChunkedBody}

isIn :: LazyByteString -> LazyByteString -> Bool
isIn piece whole = LazyBytes.toStrict piece `Bytes.isInfixOf` LazyBytes.toStrict whole
