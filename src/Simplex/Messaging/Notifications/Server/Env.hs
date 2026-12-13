{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE KindSignatures #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedLists #-}
{-# LANGUAGE OverloadedStrings #-}

module Simplex.Messaging.Notifications.Server.Env
  ( NtfServerConfig (..),
    NtfEnv (..),
    NtfSubscriber (..),
    SMPSubscriberVar,
    SMPSubscriber (..),
    NtfPushServer (..),
    PushClientVar,
    PushWorker (..),
    PushWorkerVar,
    NtfRequest (..),
    NtfServerClient (..),
    RingLimits (..),
    RingLimiter (..),
    defaultRingLimits,
    newRingLimiter,
    allowRing,
    sweepRingLimiter,
    RingQuiet (..),
    newRingQuiet,
    quietRelay,
    quietRelayWindow,
    extendRelayQuiet,
    quietQueue,
    quietSubscribedQueues,
    ringQuieted,
    sweepRingQuiet,
    defaultInactiveClientExpiration,
    newNtfServerEnv,
    newNtfSubscriber,
    newNtfPushServer,
    getPushClient,
    newNtfServerClient,
  ) where

import Control.Concurrent (ThreadId)
import qualified Control.Exception as E
import Control.Logger.Simple
import Control.Monad
import Control.Monad.Except
import Control.Monad.Trans.Except
import Crypto.Random
import Data.Functor (($>))
import Data.Int (Int64)
import Simplex.Messaging.Agent.RetryInterval
import Data.List.NonEmpty (NonEmpty)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import qualified Data.Text as T
import Data.Time.Clock (getCurrentTime)
import Data.Time.Clock.System (SystemTime)
import qualified Data.X509.Validation as XV
import Network.Socket
import qualified Network.TLS as TLS
import Numeric.Natural
import Simplex.Messaging.Client (ProtocolClientError (..), SMPClientError)
import Simplex.Messaging.Client.Agent
import qualified Simplex.Messaging.Crypto as C
import Simplex.Messaging.Notifications.Protocol
import Simplex.Messaging.Notifications.Server.Push.APNS
import Simplex.Messaging.Notifications.Server.Stats
import Simplex.Messaging.Notifications.Server.Store.Postgres
import Simplex.Messaging.Notifications.Server.Store.Types
import Simplex.Messaging.Notifications.Transport (NTFVersion, VersionRangeNTF)
import Simplex.Messaging.Protocol (BasicAuth, CorrId, NotifierId, Party (..), SMPServer, SParty (..), ServiceId, Transmission)
import Simplex.Messaging.Server.Env.STM (StartOptions (..))
import Simplex.Messaging.Server.Expiration
import Simplex.Messaging.Server.QueueStore.Postgres.Config (PostgresStoreCfg (..))
import Simplex.Messaging.Session
import Simplex.Messaging.TMap (TMap)
import qualified Simplex.Messaging.TMap as TM
import Simplex.Messaging.Transport (ASrvTransport, SMPServiceRole (..), ServiceCredentials (..), THandleParams, TransportPeer (..))
import Simplex.Messaging.Transport.Credentials (genCredentials, tlsCredentials)
import Simplex.Messaging.Transport.Server (AddHTTP, ServerCredentials, TransportServerConfig, loadFingerprint, loadServerCredential)
import Simplex.Messaging.Util (liftEitherWith, tshow)
import Simplex.Messaging.Util ()
import System.Exit (exitFailure)
import System.Mem.Weak (Weak)
import UnliftIO.STM

data NtfServerConfig = NtfServerConfig
  { transports :: [(ServiceName, ASrvTransport, AddHTTP)],
    controlPort :: Maybe ServiceName,
    controlPortUserAuth :: Maybe BasicAuth,
    controlPortAdminAuth :: Maybe BasicAuth,
    subIdBytes :: Int,
    regCodeBytes :: Int,
    clientQSize :: Natural,
    pushQSize :: Natural,
    smpAgentCfg :: SMPClientAgentConfig,
    apnsConfig :: APNSPushClientConfig,
    allowTestPushProvider :: Bool,
    subsBatchSize :: Int,
    inactiveClientExpiration :: Maybe ExpirationConfig,
    dbStoreConfig :: PostgresStoreCfg,
    ntfCredentials :: ServerCredentials,
    -- send service credentials and use service subscriptions when SMP server supports them
    useServiceCreds :: Bool,
    periodicNtfsInterval :: Int, -- seconds
    -- stats config - see SMP server config
    logStatsInterval :: Maybe Int64,
    logStatsStartTime :: Int64,
    serverStatsLogFile :: FilePath,
    serverStatsBackupFile :: Maybe FilePath,
    -- | interval and file to save prometheus metrics
    prometheusInterval :: Maybe Int,
    prometheusMetricsFile :: FilePath,
    ntfServerVRange :: VersionRangeNTF,
    transportConfig :: TransportServerConfig,
    startOptions :: StartOptions,
    ringLimits :: RingLimits
  }

-- | The bounds of ringing, in seconds where they are times: the most VoIP pushes for one ring subscription and for one token
-- in the last minute and in the last hour; the age of a ring past which it is not pushed; how long ring notices are dropped
-- after a relay's subscriptions are made again (0: never); and how often one ring is let through while APNs refuses the VoIP
-- topic to the server's key.
data RingLimits = RingLimits
  { subRingsPerMinute :: Int,
    subRingsPerHour :: Int,
    tokenRingsPerMinute :: Int,
    tokenRingsPerHour :: Int,
    ringMaxAge :: Int64,
    resubscribedQuiet :: Int64,
    disallowedCheckInterval :: Int64
  }

defaultRingLimits :: RingLimits
defaultRingLimits =
  RingLimits
    { subRingsPerMinute = 3,
      subRingsPerHour = 20,
      tokenRingsPerMinute = 10,
      tokenRingsPerHour = 60,
      ringMaxAge = 30,
      resubscribedQuiet = 10,
      disallowedCheckInterval = 3600
    }

-- | The times of the VoIP pushes of the last hour, per ring subscription and per token, in memory only.
data RingLimiter = RingLimiter
  { limits :: RingLimits,
    subRings :: TVar (M.Map NtfSubscriptionId [Int64]),
    tokenRings :: TVar (M.Map NtfTokenId [Int64])
  }

newRingLimiter :: RingLimits -> IO RingLimiter
newRingLimiter limits = RingLimiter limits <$> newTVarIO M.empty <*> newTVarIO M.empty

-- | Records a ring at time now (seconds) and allows it, unless the subscription is over its limits, or the token is over its
-- limits and the subscription rang in the last hour.
allowRing :: RingLimiter -> Int64 -> NtfTokenId -> NtfSubscriptionId -> STM Bool
allowRing RingLimiter {limits = RingLimits {subRingsPerMinute, subRingsPerHour, tokenRingsPerMinute, tokenRingsPerHour}, subRings, tokenRings} now tknId subId = do
  subTimes <- recent subId subRings
  tknTimes <- recent tknId tokenRings
  -- the token's limits never refuse a subscription's first ring of the hour: contacts who ring without end cannot keep
  -- another contact from ringing the same device
  let allowed = within subRingsPerMinute subRingsPerHour subTimes && (null subTimes || within tokenRingsPerMinute tokenRingsPerHour tknTimes)
  when allowed $ do
    modifyTVar' subRings $ M.insert subId (now : subTimes)
    modifyTVar' tokenRings $ M.insert tknId (now : tknTimes)
  pure allowed
  where
    recent :: Ord k => k -> TVar (M.Map k [Int64]) -> STM [Int64]
    recent k v = filter (> now - 3600) . fromMaybe [] . M.lookup k <$> readTVar v
    within perMinute perHour ts = length (filter (> now - 60) ts) < perMinute && length ts < perHour

-- | Drops the ring times older than an hour, and the subscriptions and tokens left with none.
sweepRingLimiter :: RingLimiter -> Int64 -> STM ()
sweepRingLimiter RingLimiter {subRings, tokenRings} now = modifyTVar' subRings lastHour >> modifyTVar' tokenRings lastHour
  where
    lastHour :: M.Map k [Int64] -> M.Map k [Int64]
    lastHour = M.mapMaybe $ \ts -> case filter (> now - 3600) ts of
      [] -> Nothing
      ts' -> Just ts'

-- | When ring notices are dropped, because a relay hands over the notices it kept once a subscription is made again and a ring
-- among them may be long over: per relay, until a time (seconds), or maxBound while its subscriptions are being made again;
-- per queue, until a time after its subscription is made. A window of 0 drops nothing.
data RingQuiet = RingQuiet
  { quietWindow :: Int64,
    relayQuiet :: TVar (M.Map SMPServer Int64),
    queueQuiet :: TVar (M.Map (SMPServer, NotifierId) Int64)
  }

newRingQuiet :: Int64 -> IO RingQuiet
newRingQuiet quietWindow = RingQuiet quietWindow <$> newTVarIO M.empty <*> newTVarIO M.empty

-- | The relay's subscriptions are about to be made again: its ring notices are dropped until some are.
quietRelay :: RingQuiet -> SMPServer -> STM ()
quietRelay RingQuiet {quietWindow, relayQuiet} srv =
  when (quietWindow > 0) $ modifyTVar' relayQuiet $ M.insert srv maxBound

-- | The relay's ring notices are dropped for the window from now.
quietRelayWindow :: RingQuiet -> Int64 -> SMPServer -> STM ()
quietRelayWindow RingQuiet {quietWindow, relayQuiet} now srv =
  when (quietWindow > 0) $ modifyTVar' relayQuiet $ M.insert srv (now + quietWindow)

-- | The relay's connection or its service subscription was made again while its notices were being dropped: they are dropped
-- for the window from now.
extendRelayQuiet :: RingQuiet -> Int64 -> SMPServer -> STM ()
extendRelayQuiet RingQuiet {quietWindow, relayQuiet} now srv =
  modifyTVar' relayQuiet $ M.adjust (\t -> if t > now then now + quietWindow else t) srv

-- | A ring subscription of the queue is being made: its notices are dropped for the window from now.
quietQueue :: RingQuiet -> Int64 -> SMPServer -> NotifierId -> STM ()
quietQueue RingQuiet {quietWindow, queueQuiet} now srv nId =
  when (quietWindow > 0) $ modifyTVar' queueQuiet $ M.insert (srv, nId) (now + quietWindow)

-- | The relay answered subscriptions of these queues: the ring notices of each are dropped for the window from now, unless the
-- relay's own window lasts as long. The relay's window is not moved, so that other queues' new subscriptions cannot keep it.
quietSubscribedQueues :: RingQuiet -> Int64 -> SMPServer -> NonEmpty NotifierId -> STM ()
quietSubscribedQueues RingQuiet {quietWindow, relayQuiet, queueQuiet} now srv nIds =
  when (quietWindow > 0) $ do
    relay <- M.lookup srv <$> readTVar relayQuiet
    unless (any (>= end) relay) $ modifyTVar' queueQuiet $ \m -> foldr (\nId -> M.insertWith max (srv, nId) end) m nIds
  where
    end = now + quietWindow

ringQuieted :: RingQuiet -> Int64 -> SMPServer -> NotifierId -> STM Bool
ringQuieted RingQuiet {relayQuiet, queueQuiet} now srv nId = do
  relay <- M.lookup srv <$> readTVar relayQuiet
  queue <- M.lookup (srv, nId) <$> readTVar queueQuiet
  pure $ any (> now) relay || any (> now) queue

-- | Drops the relays and queues whose ring notices are no longer dropped.
sweepRingQuiet :: RingQuiet -> Int64 -> STM ()
sweepRingQuiet RingQuiet {relayQuiet, queueQuiet} now = modifyTVar' relayQuiet (M.filter (> now)) >> modifyTVar' queueQuiet (M.filter (> now))

defaultInactiveClientExpiration :: ExpirationConfig
defaultInactiveClientExpiration =
  ExpirationConfig
    { ttl = 43200, -- seconds, 12 hours
      checkInterval = 3600 -- seconds, 1 hours
    }

data NtfEnv = NtfEnv
  { config :: NtfServerConfig,
    subscriber :: NtfSubscriber,
    pushServer :: NtfPushServer,
    store :: NtfPostgresStore,
    random :: TVar ChaChaDRG,
    tlsServerCreds :: TLS.Credential,
    serverIdentity :: C.KeyHash,
    serverStats :: NtfServerStats
  }

newNtfServerEnv :: NtfServerConfig -> IO NtfEnv
newNtfServerEnv config@NtfServerConfig {pushQSize, smpAgentCfg, apnsConfig, dbStoreConfig, ntfCredentials, useServiceCreds, ringLimits} = do
  random <- C.newRandom
  store <- newNtfDbStore dbStoreConfig
  tlsServerCreds <- loadServerCredential ntfCredentials
  XV.Fingerprint fp <- loadFingerprint ntfCredentials
  let dbService = if useServiceCreds then Just $ mkDbService random store else Nothing
  subscriber <- newNtfSubscriber smpAgentCfg dbService random $ resubscribedQuiet ringLimits
  pushServer <- newNtfPushServer pushQSize apnsConfig ringLimits
  serverStats <- newNtfServerStats =<< getCurrentTime
  pure NtfEnv {config, subscriber, pushServer, store, random, tlsServerCreds, serverIdentity = C.KeyHash fp, serverStats}
  where
    mkDbService g st = DBService {getCredentials, updateServiceId}
      where
        getCredentials :: SMPServer -> IO (Either SMPClientError ServiceCredentials)
        getCredentials srv = runExceptT $ do
          ExceptT (withClientDB "" st $ \db -> getNtfServiceCredentials db srv >>= mapM (mkServiceCreds db)) >>= \case
            Just (C.KeyHash kh, serviceCreds) -> do
              serviceSignKey <- liftEitherWith PCEIOError $ C.x509ToPrivate' $ snd serviceCreds
              pure ServiceCredentials {serviceRole = SRNotifier, serviceCreds, serviceCertHash = XV.Fingerprint kh, serviceSignKey}
            Nothing -> throwE PCEServiceUnavailable -- this error cannot happen, as clients never connect to unknown servers
        mkServiceCreds db = \case
          (_, Just tlsCreds) -> pure tlsCreds
          (srvId, Nothing) -> do
            cred <- genCredentials g Nothing (25, 24 * 999999) "simplex"
            let tlsCreds = tlsCredentials [cred]
            setNtfServiceCredentials db srvId tlsCreds
            pure tlsCreds
        updateServiceId :: SMPServer -> Maybe ServiceId -> IO (Either SMPClientError ())
        updateServiceId srv serviceId_ = withClientDB "" st $ \db -> updateNtfServiceId db srv serviceId_

data NtfSubscriber = NtfSubscriber
  { smpSubscribers :: TMap SMPServer SMPSubscriberVar,
    subscriberSeq :: TVar Int,
    smpAgent :: SMPClientAgent 'NotifierService,
    ringQuiet :: RingQuiet
  }

type SMPSubscriberVar = SessionVar SMPSubscriber

newNtfSubscriber :: SMPClientAgentConfig -> Maybe DBService -> TVar ChaChaDRG -> Int64 -> IO NtfSubscriber
newNtfSubscriber smpAgentCfg dbService random quietWindow = do
  smpSubscribers <- TM.emptyIO
  subscriberSeq <- newTVarIO 0
  smpAgent <- newSMPClientAgent SNotifierService smpAgentCfg dbService random
  ringQuiet <- newRingQuiet quietWindow
  pure NtfSubscriber {smpSubscribers, subscriberSeq, smpAgent, ringQuiet}

data SMPSubscriber = SMPSubscriber
  { smpServer :: SMPServer,
    smpServerId :: Int64,
    subscriberSubQ :: TQueue ServerNtfSub,
    subThreadId :: Weak ThreadId
  }

data NtfPushServer = NtfPushServer
  { pushWorkers :: TMap (Maybe T.Text, PushProvider, Int) PushWorkerVar, -- Int is the worker shard
    pushWorkerSeq :: TVar Int,
    pushQSize :: Natural,
    pushClients :: TMap PushProvider PushClientVar,
    pushClientSeq :: TVar Int,
    apnsConfig :: APNSPushClientConfig,
    ringLimiter :: RingLimiter,
    -- | the providers whose VoIP topic APNs refuses to the server's key, with the time a ring was last let through
    ringDisallowed :: TMap PushProvider Int64
  }

data PushWorker = PushWorker
  { workerQ :: TBQueue (NtfTknRec, PushNotification),
    workerThreadId :: Weak ThreadId
  }

type PushWorkerVar = SessionVar PushWorker

-- The Either communicates client-creation failure from the winner to the waiters.
type PushClientVar = SessionVar (Either E.SomeException PushProviderClient)

newNtfPushServer :: Natural -> APNSPushClientConfig -> RingLimits -> IO NtfPushServer
newNtfPushServer pushQSize apnsConfig ringLimits = do
  pushWorkers <- TM.emptyIO
  pushWorkerSeq <- newTVarIO 0
  pushClients <- TM.emptyIO
  pushClientSeq <- newTVarIO 0
  ringLimiter <- newRingLimiter ringLimits
  ringDisallowed <- TM.emptyIO
  pure NtfPushServer {pushWorkers, pushWorkerSeq, pushQSize, pushClients, pushClientSeq, apnsConfig, ringLimiter, ringDisallowed}

-- | Single-flight access to the per-provider push client with bounded retry.
-- The returned PushClientVar is the handle retryDeliver passes to removeSessVar to evict
-- this specific instance before re-fetching.
getPushClient :: NtfPushServer -> PushProvider -> IO (PushProviderClient, PushClientVar)
getPushClient s@NtfPushServer {apnsConfig = APNSPushClientConfig {reconnectInterval}} pp =
  withRetryIntervalCount reconnectInterval $ \n _delay loop -> do
    ts <- getCurrentTime
    E.try (atomically (getSessVar (pushClientSeq s) pp (pushClients s) ts) >>= either (newPushClient s pp) waitForPushClient) >>= \case
      Right result -> pure result
      Left e
        | n < 2 -> do
            logError $ "getPushClient error (" <> tshow pp <> "): " <> tshow (e :: E.SomeException)
            loop
        | otherwise -> E.throwIO e

newPushClient :: NtfPushServer -> PushProvider -> PushClientVar -> IO (PushProviderClient, PushClientVar)
newPushClient NtfPushServer {pushClients, apnsConfig} pp v = do
  r <- E.try $ case apnsProviderHost pp of
    Nothing -> pure $ \_ _ -> pure ()
    Just host -> apnsPushProviderClient <$> createAPNSPushClient host apnsConfig
  atomically $ do
    putTMVar (sessionVar v) r
    case r of
      Left _ -> removeSessVar v pp pushClients
      Right _ -> pure ()
  either E.throwIO (\c -> pure (c, v)) r

waitForPushClient :: PushClientVar -> IO (PushProviderClient, PushClientVar)
waitForPushClient v =
  atomically (readTMVar $ sessionVar v) >>= either E.throwIO (\c -> pure (c, v))

data NtfRequest
  = NtfReqNew CorrId ANewNtfEntity
  | NtfReqNewRing CorrId (NewNtfEntity 'Subscription)
  | forall e. NtfEntityI e => NtfReqCmd (SNtfEntity e) (NtfEntityRec e) (Transmission (NtfCommand e))
  | NtfReqPing CorrId NtfEntityId

data NtfServerClient = NtfServerClient
  { rcvQ :: TBQueue (NonEmpty NtfRequest),
    sndQ :: TBQueue (NonEmpty (Transmission NtfResponse)),
    ntfThParams :: THandleParams NTFVersion 'TServer,
    connected :: TVar Bool,
    rcvActiveAt :: TVar SystemTime,
    sndActiveAt :: TVar SystemTime
  }

newNtfServerClient :: Natural -> THandleParams NTFVersion 'TServer -> SystemTime -> IO NtfServerClient
newNtfServerClient qSize ntfThParams ts = do
  rcvQ <- newTBQueueIO qSize
  sndQ <- newTBQueueIO qSize
  connected <- newTVarIO True
  rcvActiveAt <- newTVarIO ts
  sndActiveAt <- newTVarIO ts
  return NtfServerClient {rcvQ, sndQ, ntfThParams, connected, rcvActiveAt, sndActiveAt}
