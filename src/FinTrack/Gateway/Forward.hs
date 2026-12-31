-- | Sends a request to the service that answers it, and its answer back, without keeping
-- either one in memory.
module FinTrack.Gateway.Forward
  ( Forwarder
  , newForwarder
  , forward
  )
where

import Control.Exception (Handler (..), IOException, bracket, catches)
import Control.Monad (unless)
import Data.Aeson ((.=))
import Data.ByteString (ByteString)
import Data.ByteString qualified as Bytes
import Data.ByteString.Builder (byteString)
import Data.CaseInsensitive (foldedCase)
import Data.Foldable (traverse_)
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.Encoding (encodeUtf8)
import Data.UUID.Types qualified as Uuid
import FinTrack.Gateway.Own (serviceUnavailable)
import FinTrack.Gateway.Person (Person (..))
import FinTrack.Service.Http (refusing)
import FinTrack.Service.Http.Combinators (Owner (..), ownerHeader, requestIdHeader, requestIdOf)
import FinTrack.Service.Log (Logger)
import FinTrack.Service.Log qualified as Log
import FinTrack.Service.Problem (tooLarge)
import Network.HTTP.Client (HttpException, Manager)
import Network.HTTP.Client qualified as Client
import Network.HTTP.Types (Header, HeaderName)
import Network.Wai

-- | Reaches the services.
data Forwarder = Forwarder
  { manager :: Manager
  , logger :: Logger
  }

-- | Prepares the connections to the services.
newForwarder :: Logger -> IO Forwarder
newForwarder logger = do
  manager <-
    Client.newManager
      Client.defaultManagerSettings
        { Client.managerResponseTimeout = Client.responseTimeoutMicro (answerSeconds * 1_000_000)
        , Client.managerConnCount = idleConnections
        }
  pure Forwarder{manager, logger}
 where
  -- A report is the slowest answer.
  answerSeconds = 45
  idleConnections = 32

-- | Asks a service on behalf of a person. It learns who owns the data, and nothing else
-- about the person.
forward
  :: Forwarder
  -> Text
  -- ^ the address of the service, such as @http://ledger:8081@
  -> Person
  -> Application
forward forwarder address person request respond = case requestBodyLength request of
  KnownLength size | size > fromIntegral maximumBody -> refusing tooLarge request respond
  _ -> do
    received <- newIORef 0
    let outgoing = outgoingRequest received address person request
    bracket (open outgoing received) (traverse_ Client.responseClose) $ \case
      Just answer -> respond (incomingAnswer answer)
      Nothing -> do
        size <- readIORef received
        refusing (if size > maximumBody then tooLarge else serviceUnavailable) request respond
 where
  open outgoing received =
    (Just <$> Client.responseOpen outgoing forwarder.manager)
      `catches` [ Handler (\exception -> failed received (Text.show (exception :: HttpException)))
                , Handler (\exception -> failed received (Text.show (exception :: IOException)))
                ]
  failed received cause = do
    size <- readIORef received
    unless (size > maximumBody) $
      Log.failure
        forwarder.logger
        "a service does not answer"
        ["request_id" .= requestIdOf request, "error" .= cause]
    pure Nothing

-- | Fits the largest file that a person sends. Each service has a lower limit for
-- everything else.
maximumBody :: Int
maximumBody = 32 * 1024 * 1024

outgoingRequest :: IORef Int -> Text -> Person -> Request -> Client.Request
outgoingRequest received address person request =
  base
    { Client.method = requestMethod request
    , Client.path = Bytes.dropWhileEnd (== slash) (Client.path base) <> rawPathInfo request
    , Client.queryString = rawQueryString request
    , Client.requestHeaders = identity <> filter (isForwarded . fst) (requestHeaders request)
    , Client.requestBody = body
    , Client.redirectCount = 0
    , Client.decompress = const False
    }
 where
  base = Client.parseRequest_ (Text.unpack address)
  slash = 47
  Owner owner = person.owner
  identity =
    [ (ownerHeader, Uuid.toASCIIBytes owner)
    , (requestIdHeader, encodeUtf8 (requestIdOf request))
    , ("Accept-Encoding", "") -- without it, the client would ask for a compressed answer
    ]
  body = case requestBodyLength request of
    KnownLength 0 -> Client.RequestBodyBS ""
    KnownLength size -> Client.RequestBodyStream (fromIntegral size) ($ limitedChunk received request)
    ChunkedBody -> Client.RequestBodyStreamChunked ($ limitedChunk received request)

-- | Gives the next piece of the body, or breaks the request when there is too much of it.
limitedChunk :: IORef Int -> Request -> IO ByteString
limitedChunk received request = do
  chunk <- getRequestBodyChunk request
  size <-
    atomicModifyIORef' received (\before -> let after = before + Bytes.length chunk in (after, after))
  if size > maximumBody then ioError (userError "the body is too large") else pure chunk

incomingAnswer :: Client.Response Client.BodyReader -> Response
incomingAnswer answer =
  responseStream (Client.responseStatus answer) headers $ \write _ ->
    let copy = do
          chunk <- Client.brRead (Client.responseBody answer)
          unless (Bytes.null chunk) (write (byteString chunk) >> copy)
     in copy
 where
  headers = noStore : filter (isReturned . fst) (Client.responseHeaders answer)
  noStore = ("Cache-Control", "no-store") :: Header

-- | What a service may know: neither the session of the person, nor what belongs to the
-- connection with the gateway, nor an owner that the caller made up.
isForwarded :: HeaderName -> Bool
isForwarded name =
  not (isOfConnection name)
    && name
      `notElem` [ "Authorization"
                , "Cookie"
                , "Host"
                , "Content-Length"
                , "Accept-Encoding"
                , "Forwarded"
                , ownerHeader
                , requestIdHeader
                ]
    && not ("x-forwarded-" `Bytes.isPrefixOf` foldedCase name)

-- | The gateway already set its own identifier.
isReturned :: HeaderName -> Bool
isReturned name = not (isOfConnection name) && name `notElem` [requestIdHeader, "Cache-Control"]

-- | The headers that RFC 9110 defines for a single connection.
isOfConnection :: HeaderName -> Bool
isOfConnection =
  ( `elem`
      [ "Connection"
      , "Keep-Alive"
      , "Proxy-Authenticate"
      , "Proxy-Authorization"
      , "Proxy-Connection"
      , "TE"
      , "Trailer"
      , "Transfer-Encoding"
      , "Upgrade"
      ]
  )
