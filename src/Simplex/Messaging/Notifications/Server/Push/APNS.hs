{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
{-# OPTIONS_GHC -Wno-unrecognised-pragmas #-}

{-# HLINT ignore "Use newtype instead of data" #-}

module Simplex.Messaging.Notifications.Server.Push.APNS
  ( PushNotification (..),
    APNSNotification (..),
    APNSNotificationBody (..),
    APNSAlertBody (..),
    APNSPushClientConfig (..),
    PushProviderError (..),
    PushProviderClient,
    APNSErrorResponse (..),
    apnsProviderHost,
    apnsNotification,
    defaultAPNSPushClientConfig,
    checkAPNSKey,
    checkAPNSCAStore,
    createAPNSPushClient,
    apnsPushProviderClient,
  ) where

import Control.Exception (Exception, evaluate, throwIO)
import Control.Logger.Simple
import Control.Monad.Except
import Control.Monad.IO.Class
import Control.Monad.Trans.Except
import Crypto.Hash.Algorithms (SHA256 (..))
import qualified Crypto.PubKey.ECC.ECDSA as EC
import qualified Crypto.PubKey.ECC.Types as ECT
import Crypto.Random (ChaChaDRG)
import qualified Crypto.Store.PKCS8 as PK
import Data.ASN1.BinaryEncoding (DER (..))
import Data.ASN1.Encoding
import Data.ASN1.Types
import Data.Aeson (ToJSON, (.=))
import qualified Data.Aeson as J
import qualified Data.Aeson.Encoding as JE
import qualified Data.Aeson.TH as JQ
import Data.Bifunctor (first)
import qualified Data.ByteString.Base64.URL as U
import Data.ByteString.Builder (lazyByteString)
import Data.ByteString.Char8 (ByteString)
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy.Char8 as LB
import qualified Data.CaseInsensitive as CI
import Data.Int (Int64)
import Data.List (find, tails)
import Data.List.NonEmpty (NonEmpty (..))
import qualified Data.List.NonEmpty as L
import Data.Map.Strict (Map)
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (encodeUtf8)
import Data.Time.Clock.System
import qualified Data.X509 as X
import qualified Data.X509.CertificateStore as XS
import Network.HPACK.Token as HT
import Network.HTTP.Types (Status)
import qualified Network.HTTP.Types as N
import Network.HTTP2.Client (Request)
import qualified Network.HTTP2.Client as H
import Network.Socket (HostName, ServiceName)
import qualified Simplex.Messaging.Crypto as C
import Simplex.Messaging.Notifications.Protocol
import Simplex.Messaging.Agent.RetryInterval (RetryInterval (..))
import Simplex.Messaging.Notifications.Server.Push.APNS.Internal
import Simplex.Messaging.Notifications.Server.Store.Types (NtfTknRec (..))
import Simplex.Messaging.Parsers (defaultJSON)
import Simplex.Messaging.Transport.HTTP2 (HTTP2Body (..))
import Simplex.Messaging.Transport.HTTP2.Client
import Simplex.Messaging.Util (catchAll, safeDecodeUtf8, tshow)
import System.Environment (getEnv, lookupEnv)
import System.IO.Error (ioeGetErrorString, tryIOError)
import UnliftIO.STM

data JWTHeader = JWTHeader
  { alg :: Text, -- key algorithm, ES256 for APNS
    kid :: Text -- key ID
  }
  deriving (Show)

data JWTClaims = JWTClaims
  { iss :: Text, -- issuer, team ID for APNS
    iat :: Int64 -- issue time, seconds from epoch
  }
  deriving (Show)

data JWTToken = JWTToken JWTHeader JWTClaims
  deriving (Show)

mkJWTToken :: JWTHeader -> Text -> IO JWTToken
mkJWTToken hdr iss = do
  iat <- systemSeconds <$> getSystemTime
  pure $ JWTToken hdr JWTClaims {iss, iat}

type SignedJWTToken = ByteString

$(JQ.deriveToJSON defaultJSON ''JWTHeader)

$(JQ.deriveToJSON defaultJSON ''JWTClaims)

signedJWTToken :: EC.PrivateKey -> JWTToken -> IO SignedJWTToken
signedJWTToken pk (JWTToken hdr claims) = do
  let hc = jwtEncode hdr <> "." <> jwtEncode claims
  sig <- EC.sign pk SHA256 hc
  pure $ hc <> "." <> serialize sig
  where
    jwtEncode :: ToJSON a => a -> ByteString
    jwtEncode = U.encodeUnpadded . LB.toStrict . J.encode
    serialize sig = U.encodeUnpadded $ encodeASN1' DER [Start Sequence, IntVal (EC.sign_r sig), IntVal (EC.sign_s sig), End Sequence]

readECPrivateKey :: FilePath -> IO EC.PrivateKey
readECPrivateKey f = do
  -- this pattern match is specific to APNS key type, it may need to be extended for other push providers
  [PK.Unprotected (X.PrivKeyEC X.PrivKeyEC_Named {privkeyEC_name, privkeyEC_priv})] <- PK.readKeyFile f
  pure EC.PrivateKey {private_curve = ECT.getCurveByName privkeyEC_name, private_d = privkeyEC_priv}

checkAPNSKey :: APNSPushClientConfig -> IO (Either String ())
checkAPNSKey APNSPushClientConfig {authKeyFileEnv, authKeyIdEnv} = runExceptT $ do
  keyFile <- envValue authKeyFileEnv
  _ <- envValue authKeyIdEnv
  s <- liftIO (tryIOError $ B.readFile keyFile) >>= either (throwE . unreadable) pure
  liftIO (evaluate (isP256Key $ PK.readKeyFileFromMemory s) `catchAll` \_ -> pure False) >>= \case
    True -> pure ()
    False -> throwE $ "Error: the file named by " <> authKeyFileEnv <> " is not an EC P-256 private key in PEM."
  where
    envValue name =
      liftIO (lookupEnv name) >>= \case
        Just v | not (null v) -> pure v
        _ -> throwE $ "Error: " <> name <> " is not set."
    unreadable e = "Error: the file named by " <> authKeyFileEnv <> " cannot be read (" <> ioeGetErrorString e <> ")."
    isP256Key = \case
      [PK.Unprotected (X.PrivKeyEC X.PrivKeyEC_Named {privkeyEC_name = ECT.SEC_p256r1})] -> True
      _ -> False

data PushNotification
  = PNVerification NtfRegCode
  | PNMessage (NonEmpty PNMessageData)
  | -- | PNAlert Text
    PNCheckMessages
  | PNRing RingToken PNMessageData
  deriving (Show)

data APNSNotification = APNSNotification {aps :: APNSNotificationBody, notificationData :: Maybe J.Value}
  deriving (Show)

data APNSNotificationBody
  = APNSBackground {contentAvailable :: Int}
  | APNSMutableContent {mutableContent :: Int, alert :: APNSAlertBody, category :: Maybe Text}
  | APNSAlert {alert :: APNSAlertBody, badge :: Maybe Int, sound :: Maybe Text, category :: Maybe Text}
  | APNSVoIP
  deriving (Show)

type APNSNotificationData = Map Text Text

data APNSAlertBody = APNSAlertObject {title :: Text, subtitle :: Text, body :: Text} | APNSAlertText Text
  deriving (Show)

instance ToJSON APNSAlertBody where
  toEncoding = \case
    APNSAlertObject {title, subtitle, body} -> J.pairs $ "title" .= title <> "subtitle" .= subtitle <> "body" .= body
    APNSAlertText t -> JE.text t
  toJSON = \case
    APNSAlertObject {title, subtitle, body} -> J.object ["title" .= title, "subtitle" .= subtitle, "body" .= body]
    APNSAlertText t -> J.String t

-- APNS notification types
--
-- Visible alerts:
-- {
--    "aps" : {
--       "alert" : {
--          "title" : "Game Request",
--          "subtitle" : "Five Card Draw",
--          "body" : "Bob wants to play poker"
--       },
--       "badge" : 9,
--       "sound" : "bingbong.aiff",
--       "category" : "GAME_INVITATION"
--    },
--    "gameID" : "12345678"
-- }
--
-- Simple text alert:
-- {"aps":{"alert":"you have a new message"}}
--
-- Background notification to fetch content
-- {"aps":{"content-available":1}}
--
-- Mutable content notification that must be shown but can be processed before before being shown (up to 30 sec)
-- {
--    "aps" : {
--       "category" : "SECRET",
--       "mutable-content" : 1,
--       "alert" : {
--          "title" : "Secret Message!",
--          "body"  : "(Encrypted)"
--      },
--    },
--    "ENCRYPTED_DATA" : "Salted__·öîQÊ$UDì_¶Ù∞èΩ^¬%gq∞NÿÒQùw"
-- }

data APNSPushClientConfig = APNSPushClientConfig
  { tokenTTL :: Int64,
    authKeyFileEnv :: String,
    authKeyAlg :: Text,
    authKeyIdEnv :: String,
    paddedNtfLength :: Int,
    appName :: ByteString,
    appTeamId :: Text,
    apnsPort :: ServiceName,
    http2cfg :: HTTP2ClientConfig,
    caStoreFile :: FilePath,
    reconnectInterval :: RetryInterval
  }

apnsProviderHost :: PushProvider -> Maybe HostName
apnsProviderHost = \case
  PPApnsNull -> Nothing
  PPApnsTest -> Just "localhost"
  PPApnsDev -> Just "api.sandbox.push.apple.com"
  PPApnsProd -> Just "api.push.apple.com"

defaultAPNSPushClientConfig :: ByteString -> Text -> APNSPushClientConfig
defaultAPNSPushClientConfig topic teamId =
  APNSPushClientConfig
    { tokenTTL = 1800, -- 30 minutes
      authKeyFileEnv = "APNS_KEY_FILE", -- the environment variables APNS_KEY_FILE and APNS_KEY_ID must be set, or the server would fail to start
      authKeyAlg = "ES256",
      authKeyIdEnv = "APNS_KEY_ID",
      -- the largest push, a message push, is then 3940 bytes: APNs refuses payloads over 4096 bytes
      paddedNtfLength = 2816,
      appName = topic,
      appTeamId = teamId,
      apnsPort = "443",
      http2cfg = defaultHTTP2ClientConfig {bufferSize = 16384},
      caStoreFile = "/etc/ssl/cert.pem",
      reconnectInterval = RetryInterval {initialInterval = 2000000, increaseAfter = 0, maxInterval = 10000000}
    }

data APNSPushClient = APNSPushClient
  { https2Client :: TVar (Maybe HTTP2Client),
    privateKey :: EC.PrivateKey,
    jwtHeader :: JWTHeader,
    jwtToken :: TVar (JWTToken, SignedJWTToken),
    nonceDrg :: TVar ChaChaDRG,
    apnsHost :: HostName,
    apnsCfg :: APNSPushClientConfig
  }

createAPNSPushClient :: HostName -> APNSPushClientConfig -> IO APNSPushClient
createAPNSPushClient apnsHost apnsCfg@APNSPushClientConfig {authKeyFileEnv, authKeyAlg, authKeyIdEnv, appTeamId} = do
  https2Client <- newTVarIO Nothing
  privateKey <- readECPrivateKey =<< getEnv authKeyFileEnv
  authKeyId <- T.pack <$> getEnv authKeyIdEnv
  connectHTTPS2 apnsHost apnsCfg https2Client >>= either (throwIO . userError . show) (\_ -> pure ())
  let jwtHeader = JWTHeader {alg = authKeyAlg, kid = authKeyId}
  jwtToken <- newTVarIO =<< mkApnsJWTToken appTeamId jwtHeader privateKey
  nonceDrg <- C.newRandom
  pure APNSPushClient {https2Client, privateKey, jwtHeader, jwtToken, nonceDrg, apnsHost, apnsCfg}

getApnsJWTToken :: APNSPushClient -> IO SignedJWTToken
getApnsJWTToken APNSPushClient {apnsCfg = APNSPushClientConfig {appTeamId, tokenTTL}, privateKey, jwtHeader, jwtToken} = do
  (jwt, signedJWT) <- readTVarIO jwtToken
  age <- jwtTokenAge jwt
  if age < tokenTTL
    then pure signedJWT
    else do
      t@(_, signedJWT') <- mkApnsJWTToken appTeamId jwtHeader privateKey
      atomically $ writeTVar jwtToken t
      pure signedJWT'
  where
    jwtTokenAge (JWTToken _ JWTClaims {iat}) = subtract iat . systemSeconds <$> getSystemTime

mkApnsJWTToken :: Text -> JWTHeader -> EC.PrivateKey -> IO (JWTToken, SignedJWTToken)
mkApnsJWTToken appTeamId jwtHeader privateKey = do
  jwt <- mkJWTToken jwtHeader appTeamId
  signedJWT <- signedJWTToken privateKey jwt
  pure (jwt, signedJWT)

connectHTTPS2 :: HostName -> APNSPushClientConfig -> TVar (Maybe HTTP2Client) -> IO (Either HTTP2ClientError HTTP2Client)
connectHTTPS2 apnsHost APNSPushClientConfig {apnsPort, http2cfg, caStoreFile} https2Client =
  XS.readCertificateStore caStoreFile >>= \case
    Nothing -> do
      logError $ T.pack noStore
      pure $ Left $ HCIOError noStore
    Just caStore -> do
      r <- getHTTP2Client apnsHost apnsPort (Just caStore) http2cfg disconnected
      case r of
        Right client -> atomically . writeTVar https2Client $ Just client
        Left e -> logError $ "Error connecting to APNS: " <> tshow e
      pure r
  where
    disconnected = atomically $ writeTVar https2Client Nothing
    noStore = unusableCAStore caStoreFile <> ": not connecting to " <> apnsHost <> ", no push is sent until the store is fixed"

checkAPNSCAStore :: APNSPushClientConfig -> IO (Either String ())
checkAPNSCAStore APNSPushClientConfig {caStoreFile} =
  maybe (Left $ unusableCAStore caStoreFile <> ": the server does not start until the store is fixed") (const $ Right ())
    <$> XS.readCertificateStore caStoreFile

unusableCAStore :: FilePath -> String
unusableCAStore f = "APNs CA store " <> f <> " is missing, unreadable or holds no certificate"

getApnsHTTP2Client :: APNSPushClient -> IO (Either HTTP2ClientError HTTP2Client)
getApnsHTTP2Client APNSPushClient {https2Client, apnsHost, apnsCfg} =
  readTVarIO https2Client >>= maybe (connectHTTPS2 apnsHost apnsCfg https2Client) (pure . Right)

disconnectApnsHTTP2Client :: APNSPushClient -> IO ()
disconnectApnsHTTP2Client APNSPushClient {https2Client} =
  readTVarIO https2Client >>= mapM_ closeHTTP2Client >> atomically (writeTVar https2Client Nothing)

ntfCategoryCheckMessage :: Text
ntfCategoryCheckMessage = "NTF_CAT_CHECK_MESSAGE"

apnsNotification :: NtfTknRec -> C.CbNonce -> Int -> PushNotification -> Either C.CryptoError APNSNotification
apnsNotification NtfTknRec {tknDhSecret} nonce paddedLen = \case
  PNVerification (NtfRegCode code) ->
    encrypt code $ \code' ->
      apn APNSBackground {contentAvailable = 1} . Just $ J.object ["nonce" .= nonce, "verification" .= code']
  PNMessage pnMessageData ->
    encrypt (encodePNMessages $ newestThatFit pnMessageData) $ \ntfData ->
      apn apnMutableContent . Just $ J.object ["nonce" .= nonce, "message" .= ntfData]
  -- PNAlert text -> Right $ apn (apnAlert $ APNSAlertText text) Nothing
  PNCheckMessages -> Right $ apn APNSBackground {contentAvailable = 1} . Just $ J.object ["checkMessages" .= True]
  PNRing _ notice ->
    encrypt (encodePNMessages $ notice :| []) $ \ringData ->
      apn APNSVoIP . Just $ J.object ["nonce" .= nonce, "ring" .= ringData]
  where
    encrypt :: ByteString -> (Text -> APNSNotification) -> Either C.CryptoError APNSNotification
    encrypt ntfData f = f . safeDecodeUtf8 . U.encode <$> C.cbEncrypt tknDhSecret nonce ntfData paddedLen
    apn aps notificationData = APNSNotification {aps, notificationData}
    -- the notices come oldest first: leaving out the oldest ones that do not fit the padded length keeps the push from being dropped
    newestThatFit ntfs = fromMaybe (L.last ntfs :| []) $ find fitsPadding $ mapMaybe L.nonEmpty $ tails $ L.toList ntfs
    fitsPadding ntfs = C.canPad (B.length $ encodePNMessages ntfs) paddedLen
    apnMutableContent = APNSMutableContent {mutableContent = 1, alert = APNSAlertText "New activity", category = Just ntfCategoryCheckMessage}

-- apnAlert alert = APNSAlert {alert, badge = Nothing, sound = Nothing, category = Nothing}

$(pure [])

-- a VoIP push carries no Apple-defined key: its aps dictionary is empty
instance ToJSON APNSNotificationBody where
  toJSON = \case
    APNSVoIP -> J.object []
    b -> $(JQ.mkToJSON apnsJSONOptions ''APNSNotificationBody) b
  toEncoding = \case
    APNSVoIP -> JE.emptyObject_
    b -> $(JQ.mkToEncoding apnsJSONOptions ''APNSNotificationBody) b

$(JQ.deriveToJSON defaultJSON ''APNSNotification)

apnsRequest :: APNSPushClient -> ByteString -> APNSNotification -> IO Request
apnsRequest c tkn ntf@APNSNotification {aps} = do
  signedJWT <- getApnsJWTToken c
  pure $ H.requestBuilder N.methodPost path (headers signedJWT) (lazyByteString $ J.encode ntf)
  where
    path = "/3/device/" <> tkn
    headers signedJWT =
      [ (hApnsTopic, appName (apnsCfg (c :: APNSPushClient)) <> if isVoIP then ".voip" else ""),
        (hApnsPushType, pushType aps),
        (N.hAuthorization, "bearer " <> signedJWT)
      ]
        <> [(hApnsPriority, "5") | isBackground aps]
        <> [h | isVoIP, h <- [(hApnsPriority, "10"), (hApnsExpiration, "0")]]
    isBackground = \case
      APNSBackground {} -> True
      _ -> False
    isVoIP = case aps of
      APNSVoIP -> True
      _ -> False
    pushType = \case
      APNSBackground {} -> "background"
      APNSVoIP -> "voip"
      _ -> "alert"

data PushProviderError
  = PPConnection HTTP2ClientError
  | PPCryptoError C.CryptoError
  | PPResponseError (Maybe Status) Text
  | PPTokenInvalid NTInvalidReason
  | PPRetryLater Text
  | PPPermanentError
  | PPRingTokenInvalid RingInvalidReason
  | PPRingUnanswered HTTP2ClientError
  deriving (Show, Exception)

type PushProviderClient = NtfTknRec -> PushNotification -> ExceptT PushProviderError IO ()

-- this is not a newtype on purpose to have a correct JSON encoding as a record
data APNSErrorResponse = APNSErrorResponse {reason :: Text}

$(JQ.deriveFromJSON defaultJSON ''APNSErrorResponse)

apnsPushProviderClient :: APNSPushClient -> PushProviderClient
apnsPushProviderClient c@APNSPushClient {nonceDrg, apnsCfg} tkn@NtfTknRec {token = DeviceToken _ tknStr} pn = do
  http2 <- liftHTTPS2 $ getApnsHTTP2Client c
  nonce <- atomically $ C.randomCbNonce nonceDrg
  apnsNtf <- liftEither $ first PPCryptoError $ apnsNotification tkn nonce (paddedNtfLength apnsCfg) pn
  req <- liftIO $ apnsRequest c deviceAddress apnsNtf
  HTTP2Response {response, respBody = HTTP2Body {bodyHead}} <- ExceptT $ first sendError <$> sendRequestDirect http2 req Nothing
  let status = H.responseStatus response
      reason' = maybe "" reason $ J.decodeStrict' bodyHead
  case pn of
    -- no log line is written about a ring
    PNRing {} -> ringResult status reason'
    _ -> do
      if status == Just N.ok200
        then logDebug $ "APNS response: ok" <> apnsIds response
        else logWarn $ "APNS error: " <> T.pack (show status) <> " " <> reason' <> apnsIds response
      result status reason'
  where
    deviceAddress = case pn of
      PNRing (RingToken ringTkn) _ -> ringTkn
      _ -> tknStr
    -- the request of a ring may have been written when the connection fails: it is never sent again
    sendError = case pn of
      PNRing {} -> PPRingUnanswered
      _ -> PPConnection
    apnsIds response = headerStr "apns-id" <> headerStr "apns-unique-id"
      where
        headerStr name =
          maybe "" (\(_, v) -> ", " <> name <> ": " <> safeDecodeUtf8 v) $
            find (\(t, _) -> HT.tokenKey t == CI.mk (encodeUtf8 name)) (fst (H.responseHeaders response))
    result :: Maybe Status -> Text -> ExceptT PushProviderError IO ()
    result status reason'
      | status == Just N.ok200 = pure ()
      | status == Just N.badRequest400 =
          throwE $ case reason' of
            "BadDeviceToken" -> PPTokenInvalid NTIRBadToken
            "DeviceTokenNotForTopic" -> PPTokenInvalid NTIRTokenNotForTopic
            "TopicDisallowed" -> PPPermanentError
            _ -> PPResponseError status reason'
      | status == Just N.forbidden403 = throwE $ case reason' of
          "ExpiredProviderToken" -> PPPermanentError -- there should be no point retrying it as the token was refreshed
          "InvalidProviderToken" -> PPPermanentError
          _ -> PPResponseError status reason'
      | status == Just N.gone410 = throwE $ case reason' of
          "ExpiredToken" -> PPTokenInvalid NTIRExpiredToken
          "Unregistered" -> PPTokenInvalid NTIRUnregistered
          _ -> PPRetryLater $ "410 " <> reason'
      | status == Just N.serviceUnavailable503 = liftIO (disconnectApnsHTTP2Client c) >> throwE (PPRetryLater "503")
      -- Just tooManyRequests429 -> TooManyRequests - too many requests for the same token
      | otherwise = throwE $ PPResponseError status reason'
    ringResult :: Maybe Status -> Text -> ExceptT PushProviderError IO ()
    ringResult status reason'
      | status == Just N.ok200 = pure ()
      | status == Just N.badRequest400, Just r <- lookup reason' ringTokenRefusals = throwE $ PPRingTokenInvalid r
      | status == Just N.gone410 = throwE $ PPRingTokenInvalid $ if reason' == "ExpiredToken" then RIRExpiredToken else RIRUnregistered
      | status == Just N.serviceUnavailable503 = liftIO (disconnectApnsHTTP2Client c) >> throwE (PPRetryLater "503")
      | otherwise = throwE $ PPResponseError status reason'
    ringTokenRefusals = [("BadDeviceToken", RIRBadToken), ("DeviceTokenNotForTopic", RIRTokenNotForTopic), ("TopicDisallowed", RIRTopicDisallowed)]
    liftHTTPS2 a = ExceptT $ first PPConnection <$> a
