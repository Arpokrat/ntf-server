{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE StandaloneDeriving #-}
{-# LANGUAGE TupleSections #-}
{-# OPTIONS_GHC -Wno-orphans #-}
{-# OPTIONS_GHC -fno-warn-incomplete-uni-patterns #-}

module NtfServerTests where

import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar, threadDelay)
import qualified Control.Exception as E
import Control.Logger.Simple (LogConfig (..), LogLevel (..), setLogLevel, withGlobalLogging)
import Control.Monad (forM, forM_, forever, replicateM, unless, void, when)
import qualified Data.Aeson as J
import qualified Data.Aeson.Types as JT
import Data.Bifunctor (first)
import Data.ByteArray.Encoding (Base (Base16), convertToBase)
import qualified Data.ByteString.Base64.URL as U
import Data.ByteString.Char8 (ByteString)
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as LB
import qualified Data.Aeson.KeyMap as JM
import qualified Network.HTTP.Types as N
import Data.List (isInfixOf, sort)
import Data.List.NonEmpty (NonEmpty (..))
import qualified Data.List.NonEmpty as L
import Data.Either (isLeft)
import Data.Int (Int64)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust, isNothing)
import Data.Text.Encoding (encodeUtf8)
import Data.Time.Clock (addUTCTime, diffUTCTime, getCurrentTime)
import Data.Time.Clock.System (SystemTime (..))
import qualified Data.X509 as X
import qualified Data.X509.CertificateStore as XS
import qualified Database.PostgreSQL.Simple as PSQL
import NtfClient
import SMPClient as SMP
import ServerTests
  ( createAndSecureQueue,
    sampleDhPubKey,
    samplePubKey,
    sampleSig,
    signSendRecv,
    tGet1,
    tPut1,
    (#==),
    _SEND',
    pattern Resp,
  )
import qualified Simplex.Messaging.Agent.Protocol as AP
import Simplex.Messaging.Agent.RetryInterval (RetryInterval (..))
import qualified Simplex.Messaging.Crypto as C
import Simplex.Messaging.Encoding
import Simplex.Messaging.Encoding.String (StrEncoding (..))
import Simplex.Messaging.Notifications.Protocol
import Simplex.Messaging.Notifications.Server (runNtfServerBlocking)
import Simplex.Messaging.Notifications.Server.Env (NtfServerConfig (..), RingLimiter (..), RingLimits (..), RingQuiet (..), allowRing, defaultRingLimits, extendRelayQuiet, newRingLimiter, newRingQuiet, quietQueue, quietRelay, quietRelayWindow, quietSubscribedQueues, ringQuieted, sweepRingLimiter, sweepRingQuiet)
import Simplex.Messaging.Notifications.Server.Push.APNS
import Simplex.Messaging.Notifications.Server.Store.Postgres (addNtfSubscription, closeNtfDbStore, mkNtfSubRec, newNtfDbStore)
import Simplex.Messaging.Notifications.Server.Store.Types (NtfTknRec (..))
import Simplex.Messaging.Notifications.Transport (THandleNTF)
import Simplex.Messaging.Parsers (parse, parseAll)
import Simplex.Messaging.Protocol hiding (notification)
import Simplex.Messaging.Server.Env.STM (AStoreType)
import qualified Simplex.Messaging.TMap as TM
import Simplex.Messaging.Transport
import Simplex.Messaging.Transport.Client (TransportHost (..))
import Simplex.Messaging.Transport.HTTP2.Server (HTTP2ServerConfig (..))
import Simplex.Messaging.Transport.Server (ServerCredentials (..))
import System.Directory (createDirectoryIfMissing, emptyPermissions, getPermissions, removeDirectoryRecursive, removeFile, setPermissions)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Process (callCommand)
import System.Timeout (timeout)
import Test.Hspec hiding (fit, it)
import UnliftIO.STM
import Util

ntfServerTests :: (ASrvTransport, AStoreType) -> Spec
ntfServerTests ps@(t, _) = do
  describe "Notifications server protocol syntax" $ ntfSyntaxTests t
  describe "Push provider policy" $ do
    it "rejects APNS test provider unless enabled" $ testApnsTestProviderRejected t
  describe "APNS client" $ do
    it "should validate APNS server certificate" testApnsServerCertificate
    it "should send no push to an APNS server with another CA or another host name" $ testApnsImpostorGetsNoPush t
    it "should trust only the CAs of its store: Apple's two roots refuse the mock server, with the fixtures' CA added it is accepted" $ testApnsAppleRootsStore t
    it "should refuse to connect while its CA store is missing, empty, unreadable or holds no certificate, and send pushes once it is fixed" $ testApnsUnusableStore t
    it "should refuse to start while its CA store is missing, empty, unreadable or holds no certificate, and start and send pushes with Apple's two roots and the fixtures' CA" $ testApnsStoreCheckedAtStart t
  describe "APNS push delivery" $ do
    it "resumes sending notifications after the push provider is unreachable" $ testPushWorkerResumesAfterOutage t
    it "does not connect to the push provider when the key file is not configured" testNoConnectWithoutKeyFile
  describe "Notification subscriptions (NKEY)" $ testNotificationSubscription ps createNtfQueueNKEY
  describe "Notification subscriptions (NEW with ntf creds)" $ testNotificationSubscription ps createNtfQueueNEW
  describe "Retried notification subscription" $ testRetriedNtfSubscription ps
  describe "Notification subscription address" $ testSNEWServerAddress ps
  describe "Token deleted from the database" $ do
    testDeletedTokenGetsNoPush ps
    testDeletedTokenRegistersAgain ps
  describe "Ring subscriptions" $ do
    testRingCommands ps
    testRingPush ps
    testRingRefusals ps
    testRingLimits ps
    testRingTakesNoLock ps
    testRingNotLate ps
    testRingKeptNoticesDropped ps
    testRingNewSubscriptionQuiet ps
    testRingRelayWindowNotKept ps False
    testRingRelayWindowNotKept ps True
    testRingTopicDisallowed ps
    testRingStoreLogLines

ntfSyntaxTests :: ASrvTransport -> Spec
ntfSyntaxTests (ATransport t) = do
  it "unknown command" $ ("", "abcd", "1234", ('H', 'E', 'L', 'L', 'O')) >#> ("", "abcd", "1234", NRErr $ CMD UNKNOWN)
  describe "NEW" $ do
    it "no parameters" $ (sampleSig, "bcda", "", TNEW_) >#> ("", "bcda", "", NRErr $ CMD SYNTAX)
    it "many parameters" $ (sampleSig, "cdab", "", (TNEW_, (' ', '\x01', 'A'), ('T', 'A', 'T', "abcd" :: ByteString), samplePubKey, sampleDhPubKey)) >#> ("", "cdab", "", NRErr $ CMD SYNTAX)
    it "no signature" $ ("", "dabc", "", (TNEW_, ' ', ('T', 'A', 'T', "abcd" :: ByteString), samplePubKey, sampleDhPubKey)) >#> ("", "dabc", "", NRErr $ CMD NO_AUTH)
    it "token ID" $ (sampleSig, "abcd", "12345678", (TNEW_, ' ', ('T', 'A', 'T', "abcd" :: ByteString), samplePubKey, sampleDhPubKey)) >#> ("", "abcd", "12345678", NRErr $ CMD HAS_AUTH)
  describe "TRNG" $ do
    it "no parameters" $ (sampleSig, "bcda", "12345678", TRNG_) >#> ("", "bcda", "12345678", NRErr $ CMD SYNTAX)
    it "unknown operation" $ (sampleSig, "cdab", "12345678", (TRNG_, ' ', 'X')) >#> ("", "cdab", "12345678", NRErr $ CMD SYNTAX)
    it "upper-case token" $ (sampleSig, "dabc", "12345678", (TRNG_, ' ', 'S', "ABCD" :: ByteString)) >#> ("", "dabc", "12345678", NRErr $ CMD SYNTAX)
    it "odd token length" $ (sampleSig, "abcd", "12345678", (TRNG_, ' ', 'S', "abc" :: ByteString)) >#> ("", "abcd", "12345678", NRErr $ CMD SYNTAX)
    it "empty token" $ (sampleSig, "bcda", "12345678", (TRNG_, ' ', 'S', "" :: ByteString)) >#> ("", "bcda", "12345678", NRErr $ CMD SYNTAX)
    it "trailing bytes" $ (sampleSig, "cdab", "12345678", (TRNG_, ' ', 'G', 'x')) >#> ("", "cdab", "12345678", NRErr $ CMD SYNTAX)
    it "no signature" $ ("", "dabc", "12345678", (TRNG_, ' ', 'G')) >#> ("", "dabc", "12345678", NRErr $ CMD NO_AUTH)
    it "no token ID" $ (sampleSig, "abcd", "", (TRNG_, ' ', 'G')) >#> ("", "abcd", "", NRErr $ CMD NO_AUTH)
  describe "RNEW" $ do
    it "no parameters" $ (sampleSig, "bcda", "", RNEW_) >#> ("", "bcda", "", NRErr $ CMD SYNTAX)
    it "no signature" $ do
      newSub <- sampleNewSub
      ("", "cdab", "", (RNEW_, ' ', newSub)) >#> ("", "cdab", "", NRErr $ CMD NO_AUTH)
    it "subscription ID" $ do
      newSub <- sampleNewSub
      (sampleSig, "dabc", "12345678", (RNEW_, ' ', newSub)) >#> ("", "dabc", "12345678", NRErr $ CMD HAS_AUTH)
  where
    sampleNewSub = do
      g <- C.newRandom
      (_, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
      pure $ NewNtfSub (EntityId "12345678") (SMPQueueNtf (SMPServer SMP.testHost SMP.testPort SMP.testKeyHash) (EntityId "abcd")) nKey
    (>#>) ::
      Encoding smp =>
      (Maybe TAuthorizations, ByteString, ByteString, smp) ->
      (Maybe TAuthorizations, ByteString, ByteString, NtfResponse) ->
      Expectation
    command >#> response = withAPNSMockServer $ \_ -> ntfServerTest t command `shouldReturn` response

testApnsTestProviderRejected :: ASrvTransport -> Expectation
testApnsTestProviderRejected (ATransport (t :: TProxy c 'TServer)) = do
  g <- C.newRandom
  (tknPub, tknKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
  (dhPub, _dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
  let tkn = DeviceToken PPApnsTest "abcd"
      ntfCfg = ntfServerCfg {allowTestPushProvider = False, transports = [(ntfTestPort, ATransport t, False)]}
  withNtfServerCfg ntfCfg $ \_ ->
    testNtfClient $ \(nh :: THandleNTF c 'TClient) -> do
      RespNtf "1" NoEntity (NRErr (CMD PROHIBITED)) <-
        signSendRecvNtf nh tknKey ("1", NoEntity, TNEW $ NewNtfTkn tkn tknPub dhPub)
      pure ()

testApnsServerCertificate :: Expectation
testApnsServerCertificate = withAPNSMockServer $ \_ -> do
  void $ createAPNSPushClient "localhost" apnsConfig
  createAPNSPushClient "localhost" apnsConfig {caStoreFile = "tests/fixtures/no_ca.crt"} `shouldThrow` certError "holds no certificate"
  createAPNSPushClient "localhost" apnsConfig {caStoreFile = "tests/fixtures/ca2.crt"} `shouldThrow` certError "InvalidSignature"
  createAPNSPushClient "127.0.0.1" apnsConfig `shouldThrow` certError "NameMismatch"
  where
    NtfServerConfig {apnsConfig} = ntfServerCfg
    certError s (e :: IOError) = s `isInfixOf` show e

testApnsImpostorGetsNoPush :: ASrvTransport -> Expectation
testApnsImpostorGetsNoPush (ATransport (t :: TProxy c 'TServer)) =
  withWrongNameCredentials $ \wrongName -> do
    withImpostor otherCA $ \_ ->
      createAPNSPushClient "localhost" apnsConfig `shouldThrow` certError "InvalidSignature"
    withImpostor wrongName $ \_ ->
      createAPNSPushClient "localhost" apnsConfig `shouldThrow` certError "NameMismatch"
    g <- C.newRandom
    (tknPub, tknKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (dhPub, _dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
    let tkn = DeviceToken PPApnsTest "abcd"
    withNtfServerCfg ntfCfg $ \_ ->
      testNtfClient $ \(nh :: THandleNTF c 'TClient) -> do
        let register corrId = do
              RespNtf _ NoEntity (NRTknId _ _) <- signSendRecvNtf nh tknKey (corrId, NoEntity, TNEW $ NewNtfTkn tkn tknPub dhPub)
              pure ()
        withImpostor otherCA $ \apns -> do
          register "1"
          (isNothing <$> timeout 3000000 (getMockNotification apns tkn)) `shouldReturn` True
        withImpostor wrongName $ \apns -> do
          register "2"
          (isNothing <$> timeout 3000000 (getMockNotification apns tkn)) `shouldReturn` True
        withAPNSMockServer $ \apns -> do
          register "3"
          (isJust <$> timeout 5000000 (getMockNotification apns tkn)) `shouldReturn` True
  where
    NtfServerConfig {apnsConfig} = ntfServerCfg
    ntfCfg =
      ntfServerCfg
        { transports = [(ntfTestPort, ATransport t, False)],
          apnsConfig = apnsConfig {reconnectInterval = RetryInterval {initialInterval = 100000, increaseAfter = 0, maxInterval = 200000}}
        }
    certError s (e :: IOError) = s `isInfixOf` show e
    withImpostor creds = E.bracket (getAPNSMockServer apnsMockServerConfig {https2Credentials = creds}) closeAPNSMockServer
    otherCA =
      ServerCredentials
        { caCertificateFile = Just "tests/fixtures/ca2.crt",
          privateKeyFile = "tests/fixtures/server2.key",
          certificateFile = "tests/fixtures/server2.crt"
        }
    withWrongNameCredentials action = do
      let d = "tests/tmp/apns-impostor"
          run = callCommand . unwords
      createDirectoryIfMissing True d
      (`E.finally` removeDirectoryRecursive d) $ do
        run ["openssl genpkey -algorithm ED448 -out", d </> "server.key"]
        run ["openssl req -new -subj /CN=apns.invalid -key", d </> "server.key", "-out", d </> "server.csr"]
        run ["openssl x509 -req -days 1 -set_serial 1 -extfile tests/fixtures/openssl_server.conf -extensions v3 -CA tests/fixtures/ca.crt -CAkey tests/fixtures/ca.key -in", d </> "server.csr", "-out", d </> "server.crt"]
        action
          ServerCredentials
            { caCertificateFile = Just "tests/fixtures/ca.crt",
              privateKeyFile = d </> "server.key",
              certificateFile = d </> "server.crt"
            }

testApnsAppleRootsStore :: ASrvTransport -> Expectation
testApnsAppleRootsStore (ATransport (t :: TProxy c 'TServer)) = do
  roots <- maybe [] XS.listCertificates <$> XS.readCertificateStore appleRoots
  map fingerprint roots `shouldMatchList` appleRootFingerprints
  withRootsAndFixturesCA $ \rootsAndCA -> do
    withAPNSMockServer $ \_ -> do
      createAPNSPushClient "localhost" apnsConfig {caStoreFile = appleRoots} `shouldThrow` certError "UnknownCA"
      void $ createAPNSPushClient "localhost" apnsConfig {caStoreFile = rootsAndCA}
    pushDelivered appleRoots 3000000 `shouldReturn` False
    pushDelivered rootsAndCA 5000000 `shouldReturn` True
  where
    appleRoots = "tests/fixtures/apns_roots.pem"
    appleRootFingerprints =
      [ "d7a7a0fb5d7e2731d771e9484ebcdef71d5f0c3e0a2948782bc83ee0ea699ef4",
        "e793c9b02fd8aa13e21c31228accb08119643b749c898964b1746d46c3d4cbd2"
      ]
    fingerprint :: X.SignedCertificate -> ByteString
    fingerprint = convertToBase Base16 . C.sha256Hash . X.encodeSignedObject
    NtfServerConfig {apnsConfig} = ntfServerCfg
    certError s (e :: IOError) = s `isInfixOf` show e
    withRootsAndFixturesCA action = do
      let d = "tests/tmp/apns-store"
          store = d </> "apns_roots_and_ca.pem"
      createDirectoryIfMissing True d
      (`E.finally` removeDirectoryRecursive d) $ do
        pems <- mapM B.readFile [appleRoots, "tests/fixtures/ca.crt"]
        B.writeFile store $ B.concat pems
        action store
    pushDelivered store wait = do
      g <- C.newRandom
      (tknPub, tknKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
      (dhPub, _dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
      let tkn = DeviceToken PPApnsTest "abcd"
          ntfCfg =
            ntfServerCfg
              { transports = [(ntfTestPort, ATransport t, False)],
                apnsConfig = apnsConfig {caStoreFile = store, reconnectInterval = RetryInterval {initialInterval = 100000, increaseAfter = 0, maxInterval = 200000}}
              }
      withAPNSMockServer $ \apns ->
        withNtfServerCfg ntfCfg $ \_ ->
          testNtfClient $ \(nh :: THandleNTF c 'TClient) -> do
            RespNtf "1" NoEntity (NRTknId _ _) <- signSendRecvNtf nh tknKey ("1", NoEntity, TNEW $ NewNtfTkn tkn tknPub dhPub)
            isJust <$> timeout wait (getMockNotification apns tkn)

testApnsUnusableStore :: ASrvTransport -> Expectation
testApnsUnusableStore (ATransport (t :: TProxy c 'TServer)) = do
  createDirectoryIfMissing True d
  (`E.finally` removeDirectoryRecursive d) $ do
    rootsAndCA <- B.concat <$> mapM B.readFile ["tests/fixtures/apns_roots.pem", "tests/fixtures/ca.crt"]
    fixturesCA <- maybe [] XS.listCertificates <$> XS.readCertificateStore "tests/fixtures/ca.crt"
    length fixturesCA `shouldBe` 1
    keyPem <- B.readFile "tests/fixtures/server.key"
    let missing = d </> "missing.pem"
        empty = d </> "empty.pem"
        der = d </> "ca.der"
        keyOnly = d </> "key_only.pem"
        unreadable = d </> "unreadable.pem"
        usable = d </> "usable.pem"
    B.writeFile empty ""
    B.writeFile der $ B.concat $ map X.encodeSignedObject fixturesCA
    B.writeFile keyOnly keyPem
    B.writeFile unreadable rootsAndCA
    readable <- getPermissions unreadable
    setPermissions unreadable emptyPermissions
    B.readFile unreadable `shouldThrow` anyIOException
    B.writeFile usable rootsAndCA
    withAPNSMockServer $ \_ -> do
      forM_ [missing, empty, der, keyOnly, unreadable] $ \store ->
        createAPNSPushClient "localhost" apnsConfig {caStoreFile = store} `shouldThrow` storeError store
      void $ createAPNSPushClient "localhost" apnsConfig {caStoreFile = usable}
    g <- C.newRandom
    (tknPub, tknKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (dhPub, _dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
    let tkn = DeviceToken PPApnsTest "abcd"
        store = d </> "cert.pem"
        ntfCfg =
          ntfServerCfg
            { transports = [(ntfTestPort, ATransport t, False)],
              apnsConfig = apnsConfig {caStoreFile = store, reconnectInterval = RetryInterval {initialInterval = 100000, increaseAfter = 0, maxInterval = 200000}}
            }
    B.writeFile store rootsAndCA
    withAPNSMockServer $ \apns ->
      withNtfServerCfg ntfCfg $ \_ ->
        testNtfClient $ \(nh :: THandleNTF c 'TClient) -> do
          let pushAfterRegistration corrId wait = do
                RespNtf _ NoEntity (NRTknId _ _) <- signSendRecvNtf nh tknKey (corrId, NoEntity, TNEW $ NewNtfTkn tkn tknPub dhPub)
                isJust <$> timeout wait (getMockNotification apns tkn)
          removeFile store
          pushAfterRegistration "1" 3000000 `shouldReturn` False
          B.writeFile store ""
          pushAfterRegistration "2" 3000000 `shouldReturn` False
          B.writeFile store keyPem
          pushAfterRegistration "3" 3000000 `shouldReturn` False
          B.writeFile store rootsAndCA
          setPermissions store emptyPermissions
          pushAfterRegistration "4" 3000000 `shouldReturn` False
          setPermissions store readable
          pushAfterRegistration "5" 5000000 `shouldReturn` True
          removeFile store
          pushAfterRegistration "6" 3000000 `shouldReturn` True
  where
    d = "tests/tmp/apns-unusable-store"
    NtfServerConfig {apnsConfig} = ntfServerCfg
    storeError store (e :: IOError) = ("APNs CA store " <> store <> " is missing, unreadable or holds no certificate") `isInfixOf` show e

testApnsStoreCheckedAtStart :: ASrvTransport -> Expectation
testApnsStoreCheckedAtStart (ATransport (t :: TProxy c 'TServer)) = do
  createDirectoryIfMissing True d
  (`E.finally` removeDirectoryRecursive d) $ do
    rootsAndCA <- B.concat <$> mapM B.readFile ["tests/fixtures/apns_roots.pem", "tests/fixtures/ca.crt"]
    fixturesCA <- maybe [] XS.listCertificates <$> XS.readCertificateStore "tests/fixtures/ca.crt"
    length fixturesCA `shouldBe` 1
    keyPem <- B.readFile "tests/fixtures/server.key"
    let missing = d </> "missing.pem"
        empty = d </> "empty.pem"
        der = d </> "ca.der"
        keyOnly = d </> "key_only.pem"
        unreadable = d </> "unreadable.pem"
        usable = d </> "usable.pem"
    B.writeFile empty ""
    B.writeFile der $ B.concat $ map X.encodeSignedObject fixturesCA
    B.writeFile keyOnly keyPem
    B.writeFile unreadable rootsAndCA
    setPermissions unreadable emptyPermissions
    B.readFile unreadable `shouldThrow` anyIOException
    B.writeFile usable rootsAndCA
    forM_ [missing, empty, der, keyOnly, unreadable] $ \store -> do
      checkAPNSCAStore (apnsCfg store) `shouldReturn` Left ("APNs CA store " <> store <> " is missing, unreadable or holds no certificate: the server does not start until the store is fixed")
      started <- newEmptyTMVarIO
      r <- timeout 5000000 (E.try $ runNtfServerBlocking started $ ntfCfg store)
      r `shouldBe` Just (Left $ ExitFailure 1)
      atomically (tryReadTMVar started) `shouldReturn` Nothing
    checkAPNSCAStore (apnsCfg usable) `shouldReturn` Right ()
    g <- C.newRandom
    (tknPub, tknKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (dhPub, _dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
    let tkn = DeviceToken PPApnsTest "abcd"
    withAPNSMockServer $ \apns ->
      withNtfServerCfg (ntfCfg usable) $ \_ ->
        testNtfClient $ \(nh :: THandleNTF c 'TClient) -> do
          RespNtf "1" NoEntity (NRTknId _ _) <- signSendRecvNtf nh tknKey ("1", NoEntity, TNEW $ NewNtfTkn tkn tknPub dhPub)
          (isJust <$> timeout 5000000 (getMockNotification apns tkn)) `shouldReturn` True
  where
    d = "tests/tmp/apns-store-at-start"
    NtfServerConfig {apnsConfig} = ntfServerCfg
    apnsCfg store = apnsConfig {caStoreFile = store, reconnectInterval = RetryInterval {initialInterval = 100000, increaseAfter = 0, maxInterval = 200000}}
    ntfCfg store = ntfServerCfg {transports = [(ntfTestPort, ATransport t, False)], apnsConfig = apnsCfg store}

testPushWorkerResumesAfterOutage :: ASrvTransport -> Expectation
testPushWorkerResumesAfterOutage (ATransport (t :: TProxy c 'TServer)) = do
  g <- C.newRandom
  (tknPub, tknKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
  (dhPub, _dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
  let tkn = DeviceToken PPApnsTest "abcd"
      newTkn = NewNtfTkn tkn tknPub dhPub
  withNtfServerCfg ntfCfg $ \_ ->
    testNtfClient $ \(nh :: THandleNTF c 'TClient) -> do
      RespNtf "1" NoEntity (NRTknId _ _) <- signSendRecvNtf nh tknKey ("1", NoEntity, TNEW newTkn)
      threadDelay 1000000
      withAPNSMockServer $ \apns -> do
        RespNtf "2" NoEntity (NRTknId _ _) <- signSendRecvNtf nh tknKey ("2", NoEntity, TNEW newTkn)
        delivered <- timeout 5000000 $ getMockNotification apns tkn
        isJust delivered `shouldBe` True
  where
    NtfServerConfig {apnsConfig} = ntfServerCfg
    ntfCfg =
      ntfServerCfg
        { transports = [(ntfTestPort, ATransport t, False)],
          apnsConfig = apnsConfig {reconnectInterval = RetryInterval {initialInterval = 100000, increaseAfter = 0, maxInterval = 200000}}
        }

testNoConnectWithoutKeyFile :: Expectation
testNoConnectWithoutKeyFile =
  createAPNSPushClient "localhost" apnsCfgMissingKey `shouldThrow` keyFileError
  where
    NtfServerConfig {apnsConfig} = ntfServerCfg
    apnsCfgMissingKey = apnsConfig {authKeyFileEnv = "APNS_KEY_FILE_MISSING"}
    keyFileError (e :: IOError) = "APNS_KEY_FILE_MISSING" `isInfixOf` show e

testDeletedTokenGetsNoPush :: (ASrvTransport, AStoreType) -> Spec
testDeletedTokenGetsNoPush (ATransport t, msType) =
  it "should send no push for a token deleted from the database while the server runs" $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (tknPub, tknKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (dhPub, dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
    let tkn = DeviceToken PPApnsTest "abcd"
    withAPNSMockServer $ \apns ->
      ntfTest t $ \nh ->
        smpTest2 t msType $ \rh sh -> do
          ((sId, rId, rKey, _), nId, _) <- createNtfQueueNKEY rh sPub nPub
          RespNtf "1" NoEntity (NRTknId tId ntfDh) <- signSendRecvNtf nh tknKey ("1", NoEntity, TNEW $ NewNtfTkn tkn tknPub dhPub)
          APNSMockRequest {notification = APNSNotification {notificationData = Just ntfData}} <- getMockNotification apns tkn
          let Right verification = ntfData .-> "verification"
              Right nonce = C.cbNonce <$> ntfData .-> "nonce"
              Right code = NtfRegCode <$> C.cbDecrypt (C.dh' ntfDh dhPriv) nonce verification
          RespNtf "2" _ NROk <- signSendRecvNtf nh tknKey ("2", tId, TVFY code)
          RespNtf "3" _ (NRSubId _) <- signSendRecvNtf nh tknKey ("3", NoEntity, SNEW $ NewNtfSub tId (SMPQueueNtf srv nId) nKey)
          threadDelay 50000
          let sendAndAck corrId msg = do
                Resp _ _ OK <- signSendRecv sh sKey (corrId, sId, _SEND' msg)
                Resp "" _ (MSG RcvMessage {msgId}) <- tGet1 rh
                Resp "ack" _ OK <- signSendRecv rh rKey ("ack", rId, ACK msgId)
                pure ()
          sendAndAck "4" "hello"
          APNSMockRequest {notification = APNSNotification {aps = APNSMutableContent {}}} <- getMockNotification apns tkn
          deleteToken tId `shouldReturn` 1
          sendAndAck "5" "hello 2"
          (isNothing <$> timeout 2000000 (getMockNotification apns tkn)) `shouldReturn` True
          RespNtf "6" _ (NRErr AUTH) <- signSendRecvNtf nh tknKey ("6", tId, TCHK)
          pure ()
  where
    srv = SMPServer SMP.testHost SMP.testPort SMP.testKeyHash
    deleteToken tId =
      E.bracket (PSQL.connect ntfTestServerDBConnectInfo) PSQL.close $ \db -> do
        _ <- PSQL.execute_ db "SET search_path TO ntf_server"
        PSQL.execute db "DELETE FROM tokens WHERE token_id = ?" (PSQL.Only $ PSQL.Binary $ unEntityId tId)

testDeletedTokenRegistersAgain :: (ASrvTransport, AStoreType) -> Spec
testDeletedTokenRegistersAgain (ATransport t, msType) =
  it "should send pushes again once the client registers a deleted token again, while the server runs" $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (tknPub, tknKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (dhPub, dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
    let tkn = DeviceToken PPApnsTest "abcd"
    withAPNSMockServer $ \apns ->
      ntfTest t $ \nh ->
        smpTest2 t msType $ \rh sh -> do
          ((sId, rId, rKey, _), nId, _) <- createNtfQueueNKEY rh sPub nPub
          let verificationCode ntfDh = do
                APNSMockRequest {notification = APNSNotification {notificationData = Just ntfData}} <- getMockNotification apns tkn
                let Right verification = ntfData .-> "verification"
                    Right nonce = C.cbNonce <$> ntfData .-> "nonce"
                    Right code = NtfRegCode <$> C.cbDecrypt (C.dh' ntfDh dhPriv) nonce verification
                pure code
              sendAndAck corrId msg = do
                Resp _ _ OK <- signSendRecv sh sKey (corrId, sId, _SEND' msg)
                Resp "" _ (MSG RcvMessage {msgId}) <- tGet1 rh
                Resp "ack" _ OK <- signSendRecv rh rKey ("ack", rId, ACK msgId)
                pure ()
          RespNtf "1" NoEntity (NRTknId tId ntfDh) <- signSendRecvNtf nh tknKey ("1", NoEntity, TNEW $ NewNtfTkn tkn tknPub dhPub)
          code <- verificationCode ntfDh
          RespNtf "2" _ NROk <- signSendRecvNtf nh tknKey ("2", tId, TVFY code)
          RespNtf "3" _ (NRSubId _) <- signSendRecvNtf nh tknKey ("3", NoEntity, SNEW $ NewNtfSub tId (SMPQueueNtf srv nId) nKey)
          threadDelay 50000
          sendAndAck "4" "hello"
          APNSMockRequest {notification = APNSNotification {aps = APNSMutableContent {}}} <- getMockNotification apns tkn
          deleteToken tId `shouldReturn` 1
          sendAndAck "5" "hello 2"
          (isNothing <$> timeout 2000000 (getMockNotification apns tkn)) `shouldReturn` True
          RespNtf "6" _ (NRErr AUTH) <- signSendRecvNtf nh tknKey ("6", tId, TCHK)
          RespNtf "7" NoEntity (NRTknId tId' ntfDh') <- signSendRecvNtf nh tknKey ("7", NoEntity, TNEW $ NewNtfTkn tkn tknPub dhPub)
          tId' `shouldNotBe` tId
          code' <- verificationCode ntfDh'
          RespNtf "8" _ NROk <- signSendRecvNtf nh tknKey ("8", tId', TVFY code')
          RespNtf "9" _ (NRSubId _) <- signSendRecvNtf nh tknKey ("9", NoEntity, SNEW $ NewNtfSub tId' (SMPQueueNtf srv nId) nKey)
          threadDelay 50000
          sendAndAck "10" "hello 3"
          (isJust <$> timeout 5000000 (getMockNotification apns tkn)) `shouldReturn` True
          RespNtf "11" _ (NRTkn NTActive) <- signSendRecvNtf nh tknKey ("11", tId', TCHK)
          pure ()
  where
    srv = SMPServer SMP.testHost SMP.testPort SMP.testKeyHash
    deleteToken tId =
      E.bracket (PSQL.connect ntfTestServerDBConnectInfo) PSQL.close $ \db -> do
        _ <- PSQL.execute_ db "SET search_path TO ntf_server"
        PSQL.execute db "DELETE FROM tokens WHERE token_id = ?" (PSQL.Only $ PSQL.Binary $ unEntityId tId)

pattern RespNtf :: CorrId -> QueueId -> NtfResponse -> Transmission (Either ErrorType NtfResponse)
pattern RespNtf corrId queueId command <- (corrId, queueId, Right command)

deriving instance Eq NtfResponse

sendRecvNtf :: forall c e. (Transport c, NtfEntityI e) => THandleNTF c 'TClient -> (Maybe TAuthorizations, ByteString, NtfEntityId, NtfCommand e) -> IO (Transmission (Either ErrorType NtfResponse))
sendRecvNtf h@THandle {params} (sgn, corrId, qId, cmd) = do
  let TransmissionForAuth {tToSend} = encodeTransmissionForAuth params (CorrId corrId, qId, cmd)
  Right () <- tPut1 h (sgn, tToSend)
  tGet1 h

signSendRecvNtf :: forall c e. (Transport c, NtfEntityI e) => THandleNTF c 'TClient -> C.APrivateAuthKey -> (ByteString, NtfEntityId, NtfCommand e) -> IO (Transmission (Either ErrorType NtfResponse))
signSendRecvNtf h@THandle {params} (C.APrivateAuthKey a pk) (corrId, qId, cmd) = do
  let TransmissionForAuth {tForAuth, tToSend} = encodeTransmissionForAuth params (CorrId corrId, qId, cmd)
  Right () <- tPut1 h (authorize tForAuth, tToSend)
  tGet1 h
  where
    authorize t = (,Nothing) <$> case a of
      C.SEd25519 -> Just . TASignature . C.ASignature C.SEd25519 $ C.sign' pk t
      C.SEd448 -> Just . TASignature . C.ASignature C.SEd448 $ C.sign' pk t
      _ -> Nothing

(.->) :: J.Value -> J.Key -> Either String ByteString
v .-> key =
  let J.Object o = v
   in U.decodeLenient . encodeUtf8 <$> JT.parseEither (J..: key) o

testNotificationSubscription :: (ASrvTransport, AStoreType) -> CreateQueueFunc -> Spec
testNotificationSubscription (ATransport t, msType) createQueue =
  it "should create notification subscription and notify when message is received" $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (tknPub, tknKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (dhPub, dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
    let tkn = DeviceToken PPApnsTest "abcd"
    withAPNSMockServer $ \apns ->
      ntfTest t $ \nh -> do
        v <- newEmptyTMVarIO
        smpTest2 t msType $ \rh sh -> do
          ((sId, rId, rKey, rcvDhSecret), nId, rcvNtfDhSecret) <- createQueue rh sPub nPub
          -- register and verify token
          RespNtf "1" NoEntity (NRTknId tId ntfDh) <- signSendRecvNtf nh tknKey ("1", NoEntity, TNEW $ NewNtfTkn tkn tknPub dhPub)
          APNSMockRequest {notification = APNSNotification {aps = APNSBackground _, notificationData = Just ntfData}} <-
            getMockNotification apns tkn
          let dhSecret = C.dh' ntfDh dhPriv
              decryptCode nd =
                let Right verification = nd .-> "verification"
                    Right nonce = C.cbNonce <$> nd .-> "nonce"
                    Right pt = C.cbDecrypt dhSecret nonce verification
                 in NtfRegCode pt
          let code = decryptCode ntfData
          -- test repeated request - should return the same token ID
          RespNtf "1a" NoEntity (NRTknId tId1 ntfDh1) <- signSendRecvNtf nh tknKey ("1a", NoEntity, TNEW $ NewNtfTkn tkn tknPub dhPub)
          tId1 `shouldBe` tId
          ntfDh1 `shouldBe` ntfDh
          APNSMockRequest {notification = APNSNotification {aps = APNSBackground _, notificationData = Just ntfData1}} <-
            getMockNotification apns tkn
          let code1 = decryptCode ntfData1
          code `shouldBe` code1
          RespNtf "2" _ NROk <- signSendRecvNtf nh tknKey ("2", tId, TVFY code)
          RespNtf "2a" _ (NRTkn NTActive) <- signSendRecvNtf nh tknKey ("2a", tId, TCHK)
          -- ntf server subscribes to queue notifications
          let srv = SMPServer SMP.testHost SMP.testPort SMP.testKeyHash
              q = SMPQueueNtf srv nId
          RespNtf "4" _ (NRSubId _subId) <- signSendRecvNtf nh tknKey ("4", NoEntity, SNEW $ NewNtfSub tId q nKey)
          -- send message
          threadDelay 50000
          Resp "5" _ OK <- signSendRecv sh sKey ("5", sId, _SEND' "hello")
          -- receive notification
          APNSMockRequest {notification} <- getMockNotification apns tkn
          let APNSNotification {aps = APNSMutableContent {}, notificationData = Just ntfData'} = notification
              Right nonce' = C.cbNonce <$> ntfData' .-> "nonce"
              Right message = ntfData' .-> "message"
              Right ntfDataDecrypted = C.cbDecrypt dhSecret nonce' message
              Right pnMsgs1 = parse pnMessagesP (AP.INTERNAL "error parsing PNMessageData") ntfDataDecrypted
              PNMessageData {smpQueue = SMPQueueNtf {smpServer, notifierId}, nmsgNonce, encNMsgMeta} = L.last pnMsgs1
              Right nMsgMeta = C.cbDecrypt rcvNtfDhSecret nmsgNonce encNMsgMeta
              Right NMsgMeta {msgId, msgTs} = parse smpP (AP.INTERNAL "error parsing NMsgMeta") nMsgMeta
          smpServer `shouldBe` srv
          notifierId `shouldBe` nId
          -- receive message
          Resp "" _ (MSG RcvMessage {msgId = mId1, msgBody = EncRcvMsgBody body}) <- tGet1 rh
          Right ClientRcvMsgBody {msgTs = mTs, msgBody} <- pure $ parseAll clientRcvMsgBodyP =<< first show (C.cbDecrypt rcvDhSecret (C.cbNonce mId1) body)
          mId1 `shouldBe` msgId
          mTs `shouldBe` msgTs
          (msgBody, "hello") #== "delivered from queue"
          Resp "6" _ OK <- signSendRecv rh rKey ("6", rId, ACK mId1)
          -- replace token
          let tkn' = DeviceToken PPApnsTest "efgh"
          RespNtf "7" tId' NROk <- signSendRecvNtf nh tknKey ("7", tId, TRPL tkn')
          tId `shouldBe` tId'
          APNSMockRequest {notification = APNSNotification {aps = APNSBackground _, notificationData = Just ntfData2}} <-
            getMockNotification apns tkn'
          let Right verification2 = ntfData2 .-> "verification"
              Right nonce2 = C.cbNonce <$> ntfData2 .-> "nonce"
              Right code2 = NtfRegCode <$> C.cbDecrypt dhSecret nonce2 verification2
          RespNtf "8" _ NROk <- signSendRecvNtf nh tknKey ("8", tId, TVFY code2)
          RespNtf "8a" _ (NRTkn NTActive) <- signSendRecvNtf nh tknKey ("8a", tId, TCHK)
          -- send message
          Resp "9" _ OK <- signSendRecv sh sKey ("9", sId, _SEND' "hello 2")
          APNSMockRequest {notification = notification3} <- getMockNotification apns tkn'
          let APNSNotification {aps = APNSMutableContent {}, notificationData = Just ntfData3} = notification3
              Right nonce3 = C.cbNonce <$> ntfData3 .-> "nonce"
              Right message3 = ntfData3 .-> "message"
              Right ntfDataDecrypted3 = C.cbDecrypt dhSecret nonce3 message3
              Right pnMsgs2 = parse pnMessagesP (AP.INTERNAL "error parsing PNMessageData") ntfDataDecrypted3
              PNMessageData {smpQueue = SMPQueueNtf {smpServer = smpServer3, notifierId = notifierId3}} = L.last pnMsgs2
          smpServer3 `shouldBe` srv
          notifierId3 `shouldBe` nId
          Resp "" _ (MSG RcvMessage {msgId = mId2, msgBody = EncRcvMsgBody body2}) <- tGet1 rh
          Right ClientRcvMsgBody {msgBody = "hello 2"} <- pure $ parseAll clientRcvMsgBodyP =<< first show (C.cbDecrypt rcvDhSecret (C.cbNonce mId2) body2)
          Resp "10" _ OK <- signSendRecv rh rKey ("10", rId, ACK mId2)

          q2 <- createQueue rh sPub nPub
          atomically $ putTMVar v (sId, rId, rKey, nId, dhSecret, rcvDhSecret, tId, tkn', srv, q2)

        (sId, rId, rKey, nId, dhSecret, rcvDhSecret, tId, tkn', srv, q2) <- atomically $ readTMVar v
        let ((sId', rId', rKey', rcvDhSecret'), nId', _rcvNtfDhSecret') = q2

        RespNtf "11" _ (NRSubId _subId) <- signSendRecvNtf nh tknKey ("11", NoEntity, SNEW $ NewNtfSub tId (SMPQueueNtf srv nId') nKey)
        threadDelay 250000

        smpTest2 t msType $ \rh sh -> do
          Resp "12" _ (SOK Nothing) <- signSendRecv rh rKey ("12", rId, SUB)
          Resp "12.1" _ (SOK Nothing) <- signSendRecv rh rKey' ("12.1", rId', SUB)
          -- deliver to queue with ntf sub created while SMP was online
          Resp "14" _ OK <- signSendRecv sh sKey ("14", sId, _SEND' "hello 3")
          APNSMockRequest {notification = notification4} <- getMockNotification apns tkn'
          let APNSNotification {aps = APNSMutableContent {}, notificationData = Just ntfData4} = notification4
              Right nonce4 = C.cbNonce <$> ntfData4 .-> "nonce"
              Right message4 = ntfData4 .-> "message"
              Right ntfDataDecrypted4 = C.cbDecrypt dhSecret nonce4 message4
              Right pnMsgs4 = parse pnMessagesP (AP.INTERNAL "error parsing PNMessageData") ntfDataDecrypted4
              PNMessageData {smpQueue = SMPQueueNtf {smpServer = smpServer4, notifierId = notifierId4}} = L.last pnMsgs4
          smpServer4 `shouldBe` srv
          notifierId4 `shouldBe` nId
          Resp "" _ (MSG RcvMessage {msgId = mId3, msgBody = EncRcvMsgBody body3}) <- tGet1 rh
          Right ClientRcvMsgBody {msgBody = "hello 3"} <- pure $ parseAll clientRcvMsgBodyP =<< first show (C.cbDecrypt rcvDhSecret (C.cbNonce mId3) body3)
          Resp "15" _ OK <- signSendRecv rh rKey ("15", rId, ACK mId3)

          -- deliver to queue with ntf sub created while SMP was offline
          Resp "16" _ OK <- signSendRecv sh sKey ("16", sId', _SEND' "hello 4")
          APNSMockRequest {notification = notification5} <- getMockNotification apns tkn'
          let APNSNotification {aps = APNSMutableContent {}, notificationData = Just ntfData5} = notification5
              Right nonce5 = C.cbNonce <$> ntfData5 .-> "nonce"
              Right message5 = ntfData5 .-> "message"
              Right ntfDataDecrypted5 = C.cbDecrypt dhSecret nonce5 message5
              Right pnMsgs5 = parse pnMessagesP (AP.INTERNAL "error parsing PNMessageData") ntfDataDecrypted5
              PNMessageData {smpQueue = SMPQueueNtf {smpServer = smpServer5, notifierId = notifierId5}} = L.last pnMsgs5
          smpServer5 `shouldBe` srv
          notifierId5 `shouldBe` nId'
          Resp "" _ (MSG RcvMessage {msgId = mId4, msgBody = EncRcvMsgBody body4}) <- tGet1 rh
          Right ClientRcvMsgBody {msgBody = "hello 4"} <- pure $ parseAll clientRcvMsgBodyP =<< first show (C.cbDecrypt rcvDhSecret' (C.cbNonce mId4) body4)
          Resp "17" _ OK <- signSendRecv rh rKey' ("17", rId', ACK mId4)
          pure ()

testRetriedNtfSubscription :: (ASrvTransport, AStoreType) -> Spec
testRetriedNtfSubscription (ATransport t, msType) =
  it "should allow retrying to create notification subscription with the same token and key" $ do
    g <- C.newRandom
    (sPub, _sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    withAPNSMockServer $ \apns ->
      smpTest t msType $ \h ->
        ntfTest t $ \nh -> do
          ((_sId, _rId, _rKey, _rcvDhSecret), nId, _rcvNtfDhSecret) <- createNtfQueueNKEY h sPub nPub
          (tknKey, _dhSecret, tId, regCode) <- registerToken nh apns "abcd"
          let srv = SMPServer SMP.testHost SMP.testPort SMP.testKeyHash
              q = SMPQueueNtf srv nId
          -- fails creating subscription until token is verified
          RespNtf "2" NoEntity (NRErr AUTH) <- signSendRecvNtf nh tknKey ("2", NoEntity, SNEW $ NewNtfSub tId q nKey)
          -- verify token
          RespNtf "3" tId1 NROk <- signSendRecvNtf nh tknKey ("3", tId, TVFY regCode)
          tId1 `shouldBe` tId
          -- create subscription
          RespNtf "4" NoEntity (NRSubId subId) <- signSendRecvNtf nh tknKey ("4", NoEntity, SNEW $ NewNtfSub tId q nKey)
          -- allow retry
          RespNtf "4a" NoEntity (NRSubId subId') <- signSendRecvNtf nh tknKey ("4a", NoEntity, SNEW $ NewNtfSub tId q nKey)
          subId' `shouldBe` subId
          -- fail with another key
          (_nPub, nKey') <- atomically $ C.generateAuthKeyPair C.SEd25519 g
          RespNtf "5" NoEntity (NRErr AUTH) <- signSendRecvNtf nh tknKey ("5", NoEntity, SNEW $ NewNtfSub tId q nKey')
          -- fail with another token
          (tknKey', _dhSecret, tId', regCode') <- registerToken nh apns "efgh"
          RespNtf "6" _ NROk <- signSendRecvNtf nh tknKey' ("6", tId', TVFY regCode')
          RespNtf "7" NoEntity (NRErr AUTH) <- signSendRecvNtf nh tknKey' ("7", NoEntity, SNEW $ NewNtfSub tId' q nKey)
          pure ()

type CreateQueueFunc =
  forall c.
  Transport c =>
  THandleSMP c 'TClient ->
  SndPublicAuthKey ->
  NtfPublicAuthKey ->
  IO ((SenderId, RecipientId, RcvPrivateAuthKey, RcvDhSecret), NotifierId, C.DhSecret 'C.X25519)

testSNEWServerAddress :: (ASrvTransport, AStoreType) -> Spec
testSNEWServerAddress (ATransport t, _msType) =
  it "should reject a server without key hash or with a null byte in the host" $ do
    g <- C.newRandom
    (_nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    withAPNSMockServer $ \apns ->
      ntfTest t $ \nh -> do
        (tknKey, _dhSecret, tId, regCode) <- registerToken nh apns "abcd"
        RespNtf "2" _ NROk <- signSendRecvNtf nh tknKey ("2", tId, TVFY regCode)
        let nulHostSrv = SMPServer (THDomainName "\0" :| []) SMP.testPort SMP.testKeyHash
            emptyKeyHashSrv = SMPServer SMP.testHost SMP.testPort (C.KeyHash "")
        RespNtf "3" NoEntity (NRErr (CMD SYNTAX)) <-
          signSendRecvNtf nh tknKey ("3", NoEntity, SNEW $ NewNtfSub tId (SMPQueueNtf nulHostSrv (EntityId "abcd")) nKey)
        RespNtf "4" NoEntity (NRErr (CMD SYNTAX)) <-
          signSendRecvNtf nh tknKey ("4", NoEntity, SNEW $ NewNtfSub tId (SMPQueueNtf emptyKeyHashSrv (EntityId "abcd")) nKey)
        pure ()

createNtfQueueNKEY :: CreateQueueFunc
createNtfQueueNKEY h sPub nPub = do
  g <- C.newRandom
  (sId, rId, rKey, rcvDhSecret) <- createAndSecureQueue h sPub
  -- enable queue notifications
  (rcvNtfPubDhKey, rcvNtfPrivDhKey) <- atomically $ C.generateKeyPair g
  Resp "3" _ (NID nId rcvNtfSrvPubDhKey) <- signSendRecv h rKey ("3", rId, NKEY nPub rcvNtfPubDhKey)
  let rcvNtfDhSecret = C.dh' rcvNtfSrvPubDhKey rcvNtfPrivDhKey
  pure ((sId, rId, rKey, rcvDhSecret), nId, rcvNtfDhSecret)

registerToken :: Transport c => THandleNTF c 'TClient -> APNSMockServer -> ByteString -> IO (C.APrivateAuthKey, C.DhSecretX25519, NtfEntityId, NtfRegCode)
registerToken nh apns token = do
  g <- C.newRandom
  (tknPub, tknKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
  (dhPub, dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
  let tkn = DeviceToken PPApnsTest token
  RespNtf "1" NoEntity (NRTknId tId ntfDh) <- signSendRecvNtf nh tknKey ("1", NoEntity, TNEW $ NewNtfTkn tkn tknPub dhPub)
  APNSMockRequest {notification = APNSNotification {aps = APNSBackground _, notificationData = Just ntfData}} <-
    getMockNotification apns tkn
  let dhSecret = C.dh' ntfDh dhPriv
      decryptCode nd =
        let Right verification = nd .-> "verification"
            Right nonce = C.cbNonce <$> nd .-> "nonce"
            Right pt = C.cbDecrypt dhSecret nonce verification
         in NtfRegCode pt
  let code = decryptCode ntfData
  pure (tknKey, dhSecret, tId, code)

createNtfQueueNEW :: CreateQueueFunc
createNtfQueueNEW h sPub nPub = do
  g <- C.newRandom
  (rPub, rKey) <- atomically $ C.generateAuthKeyPair C.SEd448 g
  (dhPub, dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
  (rcvNtfPubDhKey, rcvNtfPrivDhKey) <- atomically $ C.generateKeyPair g
  let cmd = NEW (NewQueueReq rPub dhPub Nothing SMSubscribe (Just (QRMessaging Nothing)) (Just (NewNtfCreds nPub rcvNtfPubDhKey)))
  Resp "abcd" NoEntity (IDS (QIK rId sId srvDh _sndSecure _linkId _serviceId (Just (ServerNtfCreds nId rcvNtfSrvPubDhKey)))) <-
    signSendRecv h rKey ("abcd", NoEntity, cmd)
  let dhShared = C.dh' srvDh dhPriv
  Resp "dabc" rId' OK <- signSendRecv h rKey ("dabc", rId, KEY sPub)
  (rId', rId) #== "same queue ID"
  let rcvNtfDhSecret = C.dh' rcvNtfSrvPubDhKey rcvNtfPrivDhKey
  pure ((sId, rId, rKey, dhShared), nId, rcvNtfDhSecret)

ntfPushSizeTests :: Spec
ntfPushSizeTests = do
  it "should keep the largest push within APNs' payload limit of 4096 bytes" $ do
    g <- C.newRandom
    (tknPub, _) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (dhPub, dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
    nonce <- atomically $ C.randomCbNonce g
    let apnsCfg = defaultAPNSPushClientConfig "com.example.ntf-test" "TESTTEAM00"
        tkn =
          NtfTknRec
            { ntfTknId = EntityId $ B.replicate 24 't',
              token = DeviceToken PPApnsProd $ B.replicate 64 'a',
              tknStatus = NTActive,
              tknVerifyKey = tknPub,
              tknDhPrivKey = dhPriv,
              tknDhSecret = C.dh' dhPub dhPriv,
              tknRegCode = NtfRegCode $ B.replicate 32 'c',
              tknCronInterval = 0,
              tknUpdatedAt = Nothing
            }
        hosts = B.replicate 60 'r' <> "." <> B.replicate 11 's' <> ".example.com," <> B.replicate 56 'o' <> ".onion"
        Right srv = strDecode $ "smp://" <> strEncode SMP.testKeyHash <> "@" <> hosts
        record =
          PNMessageData
            { smpQueue = SMPQueueNtf srv (EntityId $ B.replicate 24 'n'),
              ntfTs = MkSystemTime 9999999999 0,
              nmsgNonce = nonce,
              encNMsgMeta = B.replicate 144 'm'
            }
        pushSize pn = either (error . show) (LB.length . J.encode) $ apnsNotification tkn nonce (paddedNtfLength apnsCfg) pn
    B.length (strEncode (srv :: SMPServer)) `shouldBe` 198
    pushSize (PNMessage $ L.fromList $ replicate 6 record) `shouldSatisfy` (<= 4096)
    pushSize (PNVerification $ NtfRegCode $ B.replicate 32 'c') `shouldSatisfy` (<= 4096)
    pushSize PNCheckMessages `shouldSatisfy` (<= 4096)
  it "should send the newest notices that fit the padding, in a push of the same size, when the six latest do not all fit" $ do
    g <- C.newRandom
    (tknPub, _) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (dhPub, dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
    nonce <- atomically $ C.randomCbNonce g
    let apnsCfg = defaultAPNSPushClientConfig "com.example.ntf-test" "TESTTEAM00"
        dhSecret = C.dh' dhPub dhPriv
        tkn =
          NtfTknRec
            { ntfTknId = EntityId $ B.replicate 24 't',
              token = DeviceToken PPApnsProd $ B.replicate 64 'a',
              tknStatus = NTActive,
              tknVerifyKey = tknPub,
              tknDhPrivKey = dhPriv,
              tknDhSecret = dhSecret,
              tknRegCode = NtfRegCode $ B.replicate 32 'c',
              tknCronInterval = 0,
              tknUpdatedAt = Nothing
            }
        server :: Int -> Int -> SMPServer
        server label onions =
          let domain = B.replicate label 'r' <> "." <> B.replicate 11 's' <> ".example.com"
              hosts = B.intercalate "," $ domain : replicate onions (B.replicate 56 'o' <> ".onion")
              Right srv = strDecode $ "smp://" <> strEncode SMP.testKeyHash <> "@" <> hosts
           in srv
        notices srvs =
          L.fromList $
            zipWith
              (\i srv -> PNMessageData {smpQueue = SMPQueueNtf srv (EntityId $ B.pack $ replicate 23 'n' <> show i), ntfTs = MkSystemTime (9999999990 + fromIntegral i) 0, nmsgNonce = nonce, encNMsgMeta = B.replicate 144 'm'})
              [1 :: Int ..]
              srvs
        times = map (\PNMessageData {ntfTs} -> ntfTs) . L.toList
        sent ntfs = do
          Right n@APNSNotification {aps = APNSMutableContent {}, notificationData = Just v} <- pure $ apnsNotification tkn nonce (paddedNtfLength apnsCfg) (PNMessage ntfs)
          Right nonce' <- pure $ C.cbNonce <$> v .-> "nonce"
          Right message <- pure $ v .-> "message"
          Right decrypted <- pure $ C.cbDecrypt dhSecret nonce' message
          Right received <- pure $ parse pnMessagesP (AP.INTERNAL "error parsing PNMessageData") decrypted
          pure (LB.length $ J.encode n, times received)
        fitting = notices $ replicate 6 $ server 60 1
        long = notices $ replicate 6 $ server 61 1
        newestOnly = notices $ replicate 5 (server 60 31) <> [server 60 1]
    B.length (strEncode $ server 60 1) `shouldBe` 198
    B.length (strEncode $ server 61 1) `shouldBe` 199
    sent fitting `shouldReturn` (3940, times fitting)
    sent long `shouldReturn` (3940, drop 1 $ times long)
    sent newestOnly `shouldReturn` (3940, drop 5 $ times newestOnly)
    either Just (const Nothing) (apnsNotification tkn nonce (paddedNtfLength apnsCfg) (PNMessage $ notices [server 60 41])) `shouldBe` Just C.CryptoLargeMsgError
  it "should give a ring one VoIP push of 3860 bytes, an empty aps and the ring queue's notice alone in its box, whatever the notice's address" $ do
    g <- C.newRandom
    (tknPub, _) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (dhPub, dhPriv :: C.PrivateKeyX25519) <- atomically $ C.generateKeyPair g
    nonce <- atomically $ C.randomCbNonce g
    let apnsCfg = defaultAPNSPushClientConfig "com.example.ntf-test" "TESTTEAM00"
        dhSecret = C.dh' dhPub dhPriv
        tkn =
          NtfTknRec
            { ntfTknId = EntityId $ B.replicate 24 't',
              token = DeviceToken PPApnsProd $ B.replicate 64 'a',
              tknStatus = NTActive,
              tknVerifyKey = tknPub,
              tknDhPrivKey = dhPriv,
              tknDhSecret = dhSecret,
              tknRegCode = NtfRegCode $ B.replicate 32 'c',
              tknCronInterval = 0,
              tknUpdatedAt = Nothing
            }
        server :: Int -> Int -> SMPServer
        server label onions =
          let domain = B.replicate label 'r' <> "." <> B.replicate 11 's' <> ".example.com"
              hosts = B.intercalate "," $ domain : replicate onions (B.replicate 56 'o' <> ".onion")
              Right srv = strDecode $ "smp://" <> strEncode SMP.testKeyHash <> "@" <> hosts
           in srv
        notice srv = PNMessageData {smpQueue = SMPQueueNtf srv (EntityId $ B.replicate 24 'n'), ntfTs = MkSystemTime 9999999999 0, nmsgNonce = nonce, encNMsgMeta = B.replicate 144 'm'}
        ringPush srv = apnsNotification tkn nonce (paddedNtfLength apnsCfg) (PNRing (RingToken $ B.replicate 64 'b') (notice srv))
        sent srv = do
          Right n@APNSNotification {aps = APNSVoIP, notificationData = Just v@(J.Object fields)} <- pure $ ringPush srv
          JM.keys fields `shouldMatchList` ["nonce", "ring"]
          Right nonce' <- pure $ C.cbNonce <$> v .-> "nonce"
          Right box <- pure $ v .-> "ring"
          Right decrypted <- pure $ C.cbDecrypt dhSecret nonce' box
          Right (PNMessageData {smpQueue = SMPQueueNtf srv' _} :| rest) <- pure $ parse pnMessagesP (AP.INTERNAL "error parsing PNMessageData") decrypted
          (srv', length rest) `shouldBe` (srv, 0)
          J.toJSON n `shouldBe` J.object ["aps" J..= J.object [], "notificationData" J..= v]
          pure $ LB.length $ J.encode n
    B.length (strEncode $ server 60 1) `shouldBe` 198
    B.length (strEncode $ server 75 38) `shouldBe` 2544
    sent (server 60 1) `shouldReturn` 3860
    sent (server 75 38) `shouldReturn` 3860
    either Just (const Nothing) (ringPush $ server 76 38) `shouldBe` Just C.CryptoLargeMsgError

ringServer :: SMPServer
ringServer = SMPServer SMP.testHost SMP.testPort SMP.testKeyHash

verifiedToken :: Transport c => THandleNTF c 'TClient -> APNSMockServer -> ByteString -> IO (C.APrivateAuthKey, C.DhSecretX25519, NtfEntityId)
verifiedToken nh apns token = do
  (tknKey, dhSecret, tId, code) <- registerToken nh apns token
  RespNtf "v" _ NROk <- signSendRecvNtf nh tknKey ("v", tId, TVFY code)
  pure (tknKey, dhSecret, tId)

waitSubActive :: Transport c => THandleNTF c 'TClient -> C.APrivateAuthKey -> NtfSubscriptionId -> IO ()
waitSubActive nh tknKey subId = loop (100 :: Int)
  where
    loop n =
      signSendRecvNtf nh tknKey ("c", subId, SCHK) >>= \case
        RespNtf "c" _ (NRSub NSActive) -> threadDelay 100000
        _ | n > 0 -> threadDelay 100000 >> loop (n - 1)
        r -> expectationFailure $ "subscription not active: " <> show r

ringLimitsCfg :: RingLimits -> ASrvTransport -> NtfServerConfig
ringLimitsCfg ringLimits t = ntfServerCfg {transports = [(ntfTestPort, t, False)], ringLimits}

noLimits :: RingLimits
noLimits = defaultRingLimits {subRingsPerMinute = 100, subRingsPerHour = 100, tokenRingsPerMinute = 100, tokenRingsPerHour = 100, resubscribedQuiet = 0}

ringTokenStatus :: NtfEntityId -> IO (Bool, Maybe ByteString)
ringTokenStatus tId =
  E.bracket (PSQL.connect ntfTestServerDBConnectInfo) PSQL.close $ \db -> do
    _ <- PSQL.execute_ db "SET search_path TO ntf_server"
    [r] <- PSQL.query db "SELECT ring_token IS NULL, ring_invalid_reason FROM tokens WHERE token_id = ?" (PSQL.Only $ PSQL.Binary $ unEntityId tId)
    pure r

lastNtfsCount :: Maybe NtfSubscriptionId -> IO Int
lastNtfsCount sub_ =
  E.bracket (PSQL.connect ntfTestServerDBConnectInfo) PSQL.close $ \db -> do
    _ <- PSQL.execute_ db "SET search_path TO ntf_server"
    [PSQL.Only n] <- case sub_ of
      Nothing -> PSQL.query_ db "SELECT count(*) FROM last_notifications"
      Just subId -> PSQL.query db "SELECT count(*) FROM last_notifications WHERE subscription_id = ?" (PSQL.Only $ PSQL.Binary $ unEntityId subId)
    pure n

-- | The lines the notification server wrote, or that name the PushKit token, other than the periodic timer's own line and
-- the debug lines of the client's TRNG commands.
ringLogLines :: ByteString -> [ByteString] -> [ByteString]
ringLogLines ringTkn = filter $ \l ->
  any (`B.isInfixOf` l) ["src/Simplex/Messaging/Notifications/", "src/Simplex/Messaging/Client", ringTkn]
    && not (any (`B.isInfixOf` l) ["Scheduled periodic notifications: ", "] TRNG - "])

-- | Runs the action with every log line of the process, at debug level, written to a file, and returns the lines.
withLogLines :: FilePath -> IO a -> IO (a, [ByteString])
withLogLines f action = do
  createDirectoryIfMissing True "tests/tmp"
  r <- withGlobalLogging LogConfig {lc_file = Just f, lc_stderr = False} $ E.bracket_ (setLogLevel LogDebug) (setLogLevel testLogLevel) action
  restoreStderrLogging
  ls <- B.lines <$> B.readFile f
  removeFile f
  pure (r, ls)

-- simple-logger keeps the closed file logger as the process's logger, and a closed logger blocks the thread that
-- fills its buffer: a logger to stderr, as the test suite's, takes its place and stays open until the process ends.
restoreStderrLogging :: IO ()
restoreStderrLogging = do
  installed <- newEmptyMVar
  _ <- forkIO $ withGlobalLogging LogConfig {lc_file = Nothing, lc_stderr = True} $ putMVar installed () >> forever (threadDelay 1000000000)
  takeMVar installed

testRingCommands :: (ASrvTransport, AStoreType) -> Spec
testRingCommands (ATransport t, msType) =
  it "should attach a PushKit token to a verified registration only, and keep ring and message subscriptions apart" $ do
    g <- C.newRandom
    (sPub, _) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub2, nKey2) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (_, nKey') <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    let ringTkn = RingToken "0123456789abcdef"
    withAPNSMockServer $ \apns ->
      smpTest t msType $ \h ->
        ntfTest t $ \nh -> do
          (_, nIdRing, _) <- createNtfQueueNKEY h sPub nPub
          (_, nIdMsg, _) <- createNtfQueueNKEY h sPub nPub2
          let qRing = SMPQueueNtf ringServer nIdRing
              qMsg = SMPQueueNtf ringServer nIdMsg
          (tknKey, _, tId, code) <- registerToken nh apns "abcd"
          RespNtf "1" _ (NRRingTkn RTSNone) <- signSendRecvNtf nh tknKey ("1", tId, TRNG RTOGet)
          RespNtf "2" _ (NRErr (CMD PROHIBITED)) <- signSendRecvNtf nh tknKey ("2", tId, TRNG $ RTOSet ringTkn)
          RespNtf "3" _ (NRRingTkn RTSNone) <- signSendRecvNtf nh tknKey ("3", tId, TRNG RTOGet)
          RespNtf "4" _ NROk <- signSendRecvNtf nh tknKey ("4", tId, TVFY code)
          RespNtf "5" tId5 (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("5", tId, TRNG $ RTOSet ringTkn)
          tId5 `shouldBe` tId
          RespNtf "6" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("6", tId, TRNG RTOGet)
          ringTokenStatus tId `shouldReturn` (False, Nothing)
          RespNtf "7" NoEntity (NRSubId ringSubId) <- signSendRecvNtf nh tknKey ("7", NoEntity, RNEW $ NewNtfSub tId qRing nKey)
          RespNtf "8" NoEntity (NRSubId ringSubId') <- signSendRecvNtf nh tknKey ("8", NoEntity, RNEW $ NewNtfSub tId qRing nKey)
          ringSubId' `shouldBe` ringSubId
          RespNtf "9" NoEntity (NRErr (CMD PROHIBITED)) <- signSendRecvNtf nh tknKey ("9", NoEntity, SNEW $ NewNtfSub tId qRing nKey)
          RespNtf "10" NoEntity (NRErr AUTH) <- signSendRecvNtf nh tknKey ("10", NoEntity, RNEW $ NewNtfSub tId qRing nKey')
          RespNtf "11" NoEntity (NRSubId msgSubId) <- signSendRecvNtf nh tknKey ("11", NoEntity, SNEW $ NewNtfSub tId qMsg nKey2)
          RespNtf "12" NoEntity (NRErr (CMD PROHIBITED)) <- signSendRecvNtf nh tknKey ("12", NoEntity, RNEW $ NewNtfSub tId qMsg nKey2)
          RespNtf "13" NoEntity (NRSubId msgSubId') <- signSendRecvNtf nh tknKey ("13", NoEntity, SNEW $ NewNtfSub tId qMsg nKey2)
          msgSubId' `shouldBe` msgSubId
          waitSubActive nh tknKey ringSubId
          (tknKey2, _, tId2) <- verifiedToken nh apns "efgh"
          RespNtf "14" NoEntity (NRErr AUTH) <- signSendRecvNtf nh tknKey2 ("14", NoEntity, RNEW $ NewNtfSub tId2 qRing nKey)
          RespNtf "15" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey2 ("15", tId2, TRNG $ RTOSet ringTkn)
          RespNtf "16" _ (NRRingTkn RTSNone) <- signSendRecvNtf nh tknKey ("16", tId, TRNG RTOGet)
          ringTokenStatus tId `shouldReturn` (True, Nothing)
          RespNtf "17" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("17", tId, TRNG $ RTOSet ringTkn)
          RespNtf "18" _ (NRRingTkn RTSNone) <- signSendRecvNtf nh tknKey2 ("18", tId2, TRNG RTOGet)
          RespNtf "19" _ (NRRingTkn RTSNone) <- signSendRecvNtf nh tknKey ("19", tId, TRNG RTODelete)
          RespNtf "20" _ (NRRingTkn RTSNone) <- signSendRecvNtf nh tknKey ("20", tId, TRNG RTOGet)
          ringTokenStatus tId `shouldReturn` (True, Nothing)
          RespNtf "21" _ (NRErr AUTH) <- signSendRecvNtf nh tknKey2 ("21", tId, TRNG RTOGet)
          RespNtf "22" _ NROk <- signSendRecvNtf nh tknKey ("22", ringSubId, SDEL)
          RespNtf "23" NoEntity (NRSubId ringSubId2) <- signSendRecvNtf nh tknKey ("23", NoEntity, SNEW $ NewNtfSub tId qRing nKey)
          ringSubId2 `shouldNotBe` ringSubId
          pure ()

testRingPush :: (ASrvTransport, AStoreType) -> Spec
testRingPush (ATransport t, msType) =
  it "should send one VoIP push of a fixed size for a ring, store no notice, write no log line, and leave message pushes unchanged" $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub2, nKey2) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    let ringTknStr = "0a1b2c3d4e5f60718293a4b5c6d7e8f9" :: ByteString
        tkn = DeviceToken PPApnsTest "abcd"
    withAPNSMockServer $ \apns ->
      ntfTest t $ \nh ->
        smpTest2 t msType $ \rh sh -> do
          ((sId, rId, rKey, _), nIdRing, rcvNtfDhRing) <- createNtfQueueNKEY rh sPub nPub
          ((sId2, rId2, rKey2, _), nIdMsg, _) <- createNtfQueueNKEY rh sPub nPub2
          let qRing = SMPQueueNtf ringServer nIdRing
              qMsg = SMPQueueNtf ringServer nIdMsg
              sendAndAck sndId rcvId rcvKey corrId msg = do
                Resp _ _ OK <- signSendRecv sh sKey (corrId, sndId, _SEND' msg)
                Resp "" _ (MSG RcvMessage {msgId}) <- tGet1 rh
                Resp "ack" _ OK <- signSendRecv rh rcvKey ("ack", rcvId, ACK msgId)
                pure msgId
          (tknKey, dhSecret, tId) <- verifiedToken nh apns "abcd"
          RespNtf "1" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("1", tId, TRNG $ RTOSet $ RingToken ringTknStr)
          RespNtf "2" NoEntity (NRSubId ringSubId) <- signSendRecvNtf nh tknKey ("2", NoEntity, RNEW $ NewNtfSub tId qRing nKey)
          RespNtf "3" NoEntity (NRSubId msgSubId) <- signSendRecvNtf nh tknKey ("3", NoEntity, SNEW $ NewNtfSub tId qMsg nKey2)
          waitSubActive nh tknKey ringSubId
          waitSubActive nh tknKey msgSubId
          ((ringMsgId, APNSMockRing {ringHeaders, ringBody}, alertPush), ringLog) <- withLogLines "tests/tmp/ntf-ring.log" $ do
            ringMsgId <- sendAndAck sId rId rKey "4" "ring"
            ring <- getMockRing apns ringTknStr
            alertPush <- timeout 2000000 $ getMockNotification apns tkn
            pure (ringMsgId, ring, alertPush)
          isNothing alertPush `shouldBe` True
          lookup "apns-push-type" ringHeaders `shouldBe` Just "voip"
          lookup "apns-topic" ringHeaders `shouldBe` Just "com.example.ntf-test.voip"
          lookup "apns-expiration" ringHeaders `shouldBe` Just "0"
          lookup "apns-priority" ringHeaders `shouldBe` Just "10"
          B.length ringBody `shouldBe` 3860
          Just (J.Object body) <- pure $ J.decodeStrict' ringBody
          JM.keys body `shouldMatchList` ["aps", "notificationData"]
          JM.lookup "aps" body `shouldBe` Just (J.object [])
          Just ringData@(J.Object ringFields) <- pure $ JM.lookup "notificationData" body
          JM.keys ringFields `shouldMatchList` ["nonce", "ring"]
          let Right nonce = C.cbNonce <$> ringData .-> "nonce"
              Right box = ringData .-> "ring"
              Right plain = C.cbDecrypt dhSecret nonce box
              Right (PNMessageData {smpQueue, nmsgNonce, encNMsgMeta} :| notices) = parse pnMessagesP (AP.INTERNAL "error parsing PNMessageData") plain
              Right nMsgMeta = C.cbDecrypt rcvNtfDhRing nmsgNonce encNMsgMeta
              Right NMsgMeta {msgId} = parse smpP (AP.INTERNAL "error parsing NMsgMeta") nMsgMeta
          length notices `shouldBe` 0
          smpQueue `shouldBe` qRing
          msgId `shouldBe` ringMsgId
          lastNtfsCount Nothing `shouldReturn` 0
          ringLogLines ringTknStr ringLog `shouldBe` []
          (APNSMockRequest {notification, rawBody}, msgLog) <- withLogLines "tests/tmp/ntf-message.log" $ do
            _ <- sendAndAck sId2 rId2 rKey2 "5" "message"
            getMockNotification apns tkn
          (isNothing <$> timeout 1000000 (getMockRing apns ringTknStr)) `shouldReturn` True
          B.length rawBody `shouldBe` 3940
          let APNSNotification {aps = APNSMutableContent {}, notificationData = Just msgData} = notification
              Right msgNonce = C.cbNonce <$> msgData .-> "nonce"
              Right msgBox = msgData .-> "message"
              Right msgPlain = C.cbDecrypt dhSecret msgNonce msgBox
              Right msgNotices = parse pnMessagesP (AP.INTERNAL "error parsing PNMessageData") msgPlain
          map (\PNMessageData {smpQueue = q} -> q) (L.toList msgNotices) `shouldBe` [qMsg]
          lastNtfsCount Nothing `shouldReturn` 1
          lastNtfsCount (Just ringSubId) `shouldReturn` 0
          any (\l -> "src/Simplex/Messaging/Notifications/" `B.isInfixOf` l && not ("Scheduled periodic notifications: " `B.isInfixOf` l)) msgLog `shouldBe` True
          _ <- sendAndAck sId rId rKey "6" "ring 2"
          APNSMockRing {ringBody = ringBody2} <- getMockRing apns ringTknStr
          B.length ringBody2 `shouldBe` 3860
          lastNtfsCount Nothing `shouldReturn` 1
          pure ()

testRingRefusals :: (ASrvTransport, AStoreType) -> Spec
testRingRefusals (ATransport (t :: TProxy c 'TServer), msType) =
  it "should clear the PushKit token APNs refuses, for the reason read back, and keep it for other errors" $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    let ringTknStr = "00112233445566778899aabbccddeeff" :: ByteString
        ringTkn = RingToken ringTknStr
    withAPNSMockServer $ \apns@APNSMockServer {ringResponses} ->
      withNtfServerCfg (ringLimitsCfg noLimits $ ATransport t) $ \_ ->
        testNtfClient $ \(nh :: THandleNTF c 'TClient) ->
          smpTest2 t msType $ \rh sh -> do
            ((sId, rId, rKey, _), nId, _) <- createNtfQueueNKEY rh sPub nPub
            (tknKey, _, tId) <- verifiedToken nh apns "abcd"
            RespNtf "1" NoEntity (NRSubId ringSubId) <- signSendRecvNtf nh tknKey ("1", NoEntity, RNEW $ NewNtfSub tId (SMPQueueNtf ringServer nId) nKey)
            waitSubActive nh tknKey ringSubId
            let ring corrId = do
                  Resp _ _ OK <- signSendRecv sh sKey (corrId, sId, _SEND' "ring")
                  Resp "" _ (MSG RcvMessage {msgId}) <- tGet1 rh
                  Resp "ack" _ OK <- signSendRecv rh rKey ("ack", rId, ACK msgId)
                  pure ()
                refusedWith resp expected = do
                  RespNtf "s" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("s", tId, TRNG $ RTOSet ringTkn)
                  atomically $ TM.insert ringTknStr resp ringResponses
                  ring "r"
                  _ <- getMockRing apns ringTknStr
                  readBack expected (30 :: Int) `shouldReturn` expected
                readBack expected n = do
                  RespNtf "g" _ (NRRingTkn st) <- signSendRecvNtf nh tknKey ("g", tId, TRNG RTOGet)
                  if st == expected || n == 0 then pure st else threadDelay 100000 >> readBack expected (n - 1)
            (_, refusalLog) <- withLogLines "tests/tmp/ntf-ring-refusals.log" $ do
              refusedWith (APNSRespError N.badRequest400 "BadDeviceToken") (RTSInvalid RIRBadToken)
              ringTokenStatus tId `shouldReturn` (True, Just "BAD")
              ring "after"
              (isNothing <$> timeout 1000000 (getMockRing apns ringTknStr)) `shouldReturn` True
              refusedWith (APNSRespError N.badRequest400 "DeviceTokenNotForTopic") (RTSInvalid RIRTokenNotForTopic)
              refusedWith (APNSRespError N.gone410 "ExpiredToken") (RTSInvalid RIRExpiredToken)
              refusedWith (APNSRespError N.gone410 "Unregistered") (RTSInvalid RIRUnregistered)
              refusedWith (APNSRespError N.gone410 "") (RTSInvalid RIRUnregistered)
              refusedWith (APNSRespError N.forbidden403 "InvalidProviderToken") RTSActive
              refusedWith (APNSRespError N.tooManyRequests429 "TooManyRequests") RTSActive
              refusedWith (APNSRespError N.badRequest400 "BadExpirationDate") RTSActive
              refusedWith APNSRespOk RTSActive
            ringLogLines ringTknStr refusalLog `shouldBe` []
            RespNtf "t" _ (NRTkn NTActive) <- signSendRecvNtf nh tknKey ("t", tId, TCHK)
            lastNtfsCount Nothing `shouldReturn` 0
            (_, failureLog) <- withLogLines "tests/tmp/ntf-ring-store-failure.log" $ do
              withPostgresNtfDb $ \db -> void $ PSQL.execute_ db "REVOKE UPDATE ON ntf_server.tokens FROM ntf_test_server_user"
              atomically $ TM.insert ringTknStr (APNSRespError N.badRequest400 "BadDeviceToken") ringResponses
              ring "f"
              _ <- getMockRing apns ringTknStr
              threadDelay 1000000
              withPostgresNtfDb $ \db -> void $ PSQL.execute_ db "GRANT UPDATE ON ntf_server.tokens TO ntf_test_server_user"
            let storeLines = filter ("STORE: " `B.isInfixOf`) failureLog
            length storeLines `shouldBe` 1
            all ("STORE: updateTknStatus, withDB, " `B.isInfixOf`) storeLines `shouldBe` True
            filter (\l -> any (`B.isInfixOf` l) ["Ring", "ring_", "VoIP", "voip", ringTknStr]) failureLog `shouldBe` []
            readBack RTSActive 1 `shouldReturn` RTSActive
            pure ()

testRingLimits :: (ASrvTransport, AStoreType) -> Spec
testRingLimits (ATransport (t :: TProxy c 'TServer), msType) =
  it "should send no VoIP push over the limits of a ring subscription and of a token, but a subscription's first ring of the hour over the token's" $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub2, nKey2) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub3, nKey3) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    let ringTknStr = "ffeeddccbbaa99887766554433221100" :: ByteString
        limits = noLimits {subRingsPerMinute = 2, subRingsPerHour = 20, tokenRingsPerMinute = 3, tokenRingsPerHour = 20}
    withAPNSMockServer $ \apns ->
      withNtfServerCfg (ringLimitsCfg limits $ ATransport t) $ \_ ->
        testNtfClient $ \(nh :: THandleNTF c 'TClient) ->
          smpTest2 t msType $ \rh sh -> do
            ((sIdA, rIdA, rKeyA, _), nIdA, _) <- createNtfQueueNKEY rh sPub nPub
            ((sIdB, rIdB, rKeyB, _), nIdB, _) <- createNtfQueueNKEY rh sPub nPub2
            ((sIdC, rIdC, rKeyC, _), nIdC, _) <- createNtfQueueNKEY rh sPub nPub3
            (tknKey, _, tId) <- verifiedToken nh apns "abcd"
            RespNtf "1" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("1", tId, TRNG $ RTOSet $ RingToken ringTknStr)
            RespNtf "2" NoEntity (NRSubId subA) <- signSendRecvNtf nh tknKey ("2", NoEntity, RNEW $ NewNtfSub tId (SMPQueueNtf ringServer nIdA) nKey)
            RespNtf "3" NoEntity (NRSubId subB) <- signSendRecvNtf nh tknKey ("3", NoEntity, RNEW $ NewNtfSub tId (SMPQueueNtf ringServer nIdB) nKey2)
            RespNtf "3c" NoEntity (NRSubId subC) <- signSendRecvNtf nh tknKey ("3c", NoEntity, RNEW $ NewNtfSub tId (SMPQueueNtf ringServer nIdC) nKey3)
            waitSubActive nh tknKey subA
            waitSubActive nh tknKey subB
            waitSubActive nh tknKey subC
            let ring sndId rcvId rcvKey = do
                  Resp _ _ OK <- signSendRecv sh sKey ("r", sndId, _SEND' "ring")
                  Resp "" _ (MSG RcvMessage {msgId}) <- tGet1 rh
                  Resp "ack" _ OK <- signSendRecv rh rcvKey ("ack", rcvId, ACK msgId)
                  isJust <$> timeout 1500000 (getMockRing apns ringTknStr)
            (_, limitLog) <- withLogLines "tests/tmp/ntf-ring-limits.log" $ do
              ring sIdA rIdA rKeyA `shouldReturn` True
              ring sIdA rIdA rKeyA `shouldReturn` True
              ring sIdA rIdA rKeyA `shouldReturn` False
              ring sIdB rIdB rKeyB `shouldReturn` True
              ring sIdB rIdB rKeyB `shouldReturn` False
              ring sIdC rIdC rKeyC `shouldReturn` True
              ring sIdC rIdC rKeyC `shouldReturn` False
            ringLogLines ringTknStr limitLog `shouldBe` []
            RespNtf "4" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("4", tId, TRNG RTOGet)
            lastNtfsCount Nothing `shouldReturn` 0
            pure ()

ntfRingLimiterTests :: Spec
ntfRingLimiterTests = do
  it "should count the rings of the last minute and of the last hour, per subscription and per token" $ do
    let limits = defaultRingLimits {subRingsPerMinute = 2, subRingsPerHour = 3, tokenRingsPerMinute = 3, tokenRingsPerHour = 4}
        tkn1 = EntityId "tkn1"
        tkn2 = EntityId "tkn2"
        [subA, subB, subC] = map EntityId ["subA", "subB", "subC"]
    rl <- newRingLimiter limits
    let allow now tkn sub = atomically $ allowRing rl now tkn sub
    allow 1000 tkn1 subA `shouldReturn` True
    allow 1001 tkn1 subA `shouldReturn` True
    allow 1002 tkn1 subA `shouldReturn` False
    allow 1003 tkn1 subB `shouldReturn` True
    allow 1004 tkn1 subB `shouldReturn` False
    allow 1005 tkn2 subC `shouldReturn` True
    allow 1061 tkn1 subA `shouldReturn` True
    allow 1062 tkn1 subB `shouldReturn` False
    allow 1121 tkn1 subA `shouldReturn` False
    allow 4599 tkn1 subA `shouldReturn` False
    allow 4600 tkn1 subA `shouldReturn` True
    rl' <- newRingLimiter limits
    let allow' now sub = atomically $ allowRing rl' now tkn2 sub
    allow' 2000 subA `shouldReturn` True
    allow' 2061 subA `shouldReturn` True
    allow' 2122 subB `shouldReturn` True
    allow' 2183 subB `shouldReturn` True
    allow' 2244 subB `shouldReturn` False
    allow' 2245 subC `shouldReturn` True
    allow' 2306 subC `shouldReturn` False
  it "should never refuse a subscription's first ring of the hour for its token's other rings: with three contacts ringing without end, a fourth rings" $ do
    let flood rl t = forM [1 .. 3 :: Int] $ \i -> atomically $ allowRing rl t tkn (EntityId $ "flood" <> B.pack (show i))
        tkn = EntityId "device"
        honest = EntityId "honest"
        everySecond = [0 .. 86399] :: [Int64]
    rl <- newRingLimiter defaultRingLimits
    results <- forM everySecond $ \t -> do
      floods <- flood rl t
      honestRang <- if t >= 3600 && t `mod` 600 == 300 then Just <$> atomically (allowRing rl t tkn honest) else pure Nothing
      pure (t, floods, honestRang)
    let honestCalls = [(t, r) | (t, _, Just r) <- results]
        honestRang = [t | (t, True) <- honestCalls]
        floodTimes i = [t | (t, fs, _) <- results, fs !! i]
        perWindow w ts = maximum $ 0 : [length (takeWhile (< t0 + w) $ dropWhile (< t0) ts) | t0 <- ts]
    length honestCalls `shouldBe` 138
    honestRang `shouldBe` [3900, 7500 .. 86400]
    forM_ [0 .. 2] $ \i -> do
      perWindow 3600 (floodTimes i) `shouldBe` 20
      perWindow 60 (floodTimes i) `shouldBe` 3
    perWindow 3600 (sort $ honestRang <> concatMap floodTimes [0 .. 2]) `shouldSatisfy` (<= 64)
    rl' <- newRingLimiter defaultRingLimits
    rare <- forM everySecond $ \t -> do
      _ <- flood rl' t
      if t `mod` 3700 == 100 then Just <$> atomically (allowRing rl' t tkn honest) else pure Nothing
    let rareCalls = [r | Just r <- rare]
    (length rareCalls, and rareCalls) `shouldBe` (24, True)
  it "should forget ring times older than an hour at each sweep, whatever the number of subscriptions and tokens" $ do
    rl@RingLimiter {subRings, tokenRings} <- newRingLimiter defaultRingLimits
    let sizes = (,) <$> (M.size <$> readTVarIO subRings) <*> (M.size <$> readTVarIO tokenRings)
    atomically (allowRing rl 1000 (EntityId "tkn1") (EntityId "subA")) `shouldReturn` True
    atomically (allowRing rl 1030 (EntityId "tkn1") (EntityId "subA")) `shouldReturn` True
    atomically (allowRing rl 1040 (EntityId "tkn2") (EntityId "subB")) `shouldReturn` True
    atomically $ sweepRingLimiter rl 2000
    sizes `shouldReturn` (2, 2)
    atomically $ sweepRingLimiter rl 4635
    sizes `shouldReturn` (1, 1)
    M.keys <$> readTVarIO subRings `shouldReturn` [EntityId "subB"]
    atomically $ sweepRingLimiter rl 4641
    sizes `shouldReturn` (0, 0)
  it "should drop the ring notices of a relay while its subscriptions are made again and for the window after, and of a queue after its ring subscription is made" $ do
    q <- newRingQuiet 10
    let relayA = SMPServer SMP.testHost "5001" SMP.testKeyHash
        relayB = SMPServer SMP.testHost "5002" SMP.testKeyHash
        nId = EntityId "nid1"
        quieted now srv = atomically $ ringQuieted q now srv nId
    quieted 100 relayA `shouldReturn` False
    atomically $ quietRelay q relayA
    quieted 100 relayA `shouldReturn` True
    quieted 100000 relayA `shouldReturn` True
    atomically $ extendRelayQuiet q 200 relayA
    quieted 209 relayA `shouldReturn` True
    quieted 210 relayA `shouldReturn` False
    atomically $ extendRelayQuiet q 300 relayA
    quieted 301 relayA `shouldReturn` False
    atomically $ quietRelayWindow q 400 relayB
    quieted 405 relayB `shouldReturn` True
    quieted 405 relayA `shouldReturn` False
    atomically $ quietQueue q 500 relayA nId
    quieted 505 relayA `shouldReturn` True
    atomically (ringQuieted q 505 relayA (EntityId "nid2")) `shouldReturn` False
    atomically $ sweepRingQuiet q 600
    quieted 505 relayA `shouldReturn` False
    off <- newRingQuiet 0
    atomically $ quietRelay off relayA >> quietQueue off 100 relayA nId
    atomically (ringQuieted off 100 relayA nId) `shouldReturn` False
  it "should end a relay's window after its reconnection whatever other queues are subscribed, and drop each subscribed queue's notices for the window after its own answer" $ do
    q@RingQuiet {queueQuiet} <- newRingQuiet 10
    let relayA = SMPServer SMP.testHost "5001" SMP.testKeyHash
        relayB = SMPServer SMP.testHost "5002" SMP.testKeyHash
        ringId = EntityId "ring"
        other1 = EntityId "other1"
        other2 = EntityId "other2"
        other3 = EntityId "other3"
        rnewId = EntityId "rnew"
        quieted now srv nId = atomically $ ringQuieted q now srv nId
        subscribed now srv nIds = atomically $ quietSubscribedQueues q now srv nIds
        stored = M.keys <$> readTVarIO queueQuiet
    atomically $ quietRelay q relayA
    subscribed 99 relayA (other1 :| [])
    stored `shouldReturn` []
    atomically $ extendRelayQuiet q 100 relayA
    subscribed 100 relayA (ringId :| [])
    stored `shouldReturn` []
    subscribed 102 relayA (other1 :| [])
    subscribed 107 relayA (other2 :| [])
    subscribed 109 relayA (other3 :| [])
    quieted 109 relayA ringId `shouldReturn` True
    quieted 110 relayA ringId `shouldReturn` False
    quieted 115 relayA ringId `shouldReturn` False
    quieted 111 relayA other1 `shouldReturn` True
    quieted 112 relayA other1 `shouldReturn` False
    quieted 118 relayA other3 `shouldReturn` True
    quieted 118 relayB other3 `shouldReturn` False
    subscribed 120 relayA (ringId :| [other1])
    quieted 129 relayA ringId `shouldReturn` True
    quieted 130 relayA ringId `shouldReturn` False
    quieted 129 relayA other2 `shouldReturn` False
    atomically $ quietQueue q 200 relayA rnewId
    subscribed 195 relayA (rnewId :| [])
    quieted 209 relayA rnewId `shouldReturn` True
    quieted 210 relayA rnewId `shouldReturn` False
    atomically $ sweepRingQuiet q 300
    stored `shouldReturn` []
    atomically $ quietRelay q relayB
    subscribed 300 relayB (ringId :| [])
    stored `shouldReturn` []
    atomically $ quietRelayWindow q 301 relayB
    quieted 310 relayB ringId `shouldReturn` True
    quieted 311 relayB ringId `shouldReturn` False
    off@RingQuiet {queueQuiet = offQueues} <- newRingQuiet 0
    atomically $ quietSubscribedQueues off 100 relayA (ringId :| [])
    M.null <$> readTVarIO offQueues `shouldReturn` True

withPostgresNtfDb :: (PSQL.Connection -> IO a) -> IO a
withPostgresNtfDb = E.bracket (PSQL.connect ntfTestServerDBConnectInfo {PSQL.connectUser = "postgres"}) PSQL.close

-- | The notification server's database and the files of its schema's tables and indexes, as WAL records name them.
data NtfWal = NtfWal ByteString [ByteString]

ntfWalInspector :: IO NtfWal
ntfWalInspector = withPostgresNtfDb $ \db -> do
  _ <- PSQL.execute_ db "CREATE EXTENSION IF NOT EXISTS pg_walinspect"
  [PSQL.Only dbOid] <- PSQL.query_ db "SELECT oid::text FROM pg_database WHERE datname = current_database()"
  rels <-
    PSQL.query_ db "SELECT pg_relation_filenode(c.oid)::text FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'ntf_server' AND pg_relation_filenode(c.oid) IS NOT NULL"
  pure $ NtfWal dbOid $ map PSQL.fromOnly rels

-- | The WAL insert position, once the WAL is flushed up to it: pg_walinspect reads flushed WAL only.
walInsertLsn :: IO ByteString
walInsertLsn = withPostgresNtfDb $ \db -> do
  [PSQL.Only lsn] <- PSQL.query_ db "SELECT pg_current_wal_insert_lsn()::text"
  let flushed n = do
        [PSQL.Only done] <- PSQL.query db "SELECT pg_current_wal_flush_lsn() >= ?::pg_lsn" (PSQL.Only lsn)
        unless (done || n == (0 :: Int)) $ threadDelay 100000 >> flushed (n - 1)
  flushed 50
  pure lsn

-- | The WAL records between two positions: resource manager, record type, block references.
walRecords :: ByteString -> ByteString -> IO [(ByteString, ByteString, ByteString)]
walRecords start end = withPostgresNtfDb $ \db -> do
  [PSQL.Only later] <- PSQL.query db "SELECT ?::pg_lsn < ?::pg_lsn" (start, end)
  if later
    then PSQL.query db "SELECT resource_manager, record_type, coalesce(block_ref, '') FROM pg_get_wal_records_info(?::pg_lsn, ?::pg_lsn)" (start, end)
    else pure []

touchesNtfTables :: NtfWal -> (ByteString, ByteString, ByteString) -> Bool
touchesNtfTables (NtfWal db rels) (_, _, blockRef) = any names $ B.words blockRef
  where
    names w = case B.split '/' $ B.takeWhile (`B.elem` "0123456789/") w of
      [_, db', rel] -> db' == db && rel `elem` rels
      _ -> False

-- | Runs the action while another transaction holds the rows of the token and of the subscription.
withRowsLocked :: NtfEntityId -> NtfSubscriptionId -> IO a -> IO a
withRowsLocked tId subId action =
  E.bracket (PSQL.connect ntfTestServerDBConnectInfo) PSQL.close $ \db -> do
    _ <- PSQL.execute_ db "SET search_path TO ntf_server"
    PSQL.begin db
    [PSQL.Only (1 :: Int)] <- PSQL.query db "SELECT 1 FROM tokens WHERE token_id = ? FOR UPDATE" (PSQL.Only $ PSQL.Binary $ unEntityId tId)
    [PSQL.Only (1 :: Int)] <- PSQL.query db "SELECT 1 FROM subscriptions WHERE subscription_id = ? FOR UPDATE" (PSQL.Only $ PSQL.Binary $ unEntityId subId)
    action `E.finally` PSQL.rollback db

testRingTakesNoLock :: (ASrvTransport, AStoreType) -> Spec
testRingTakesNoLock (ATransport t, msType) =
  it "should push a ring while its token's and subscription's rows are locked, write no WAL record of the server's tables for it, and lock and write for a message" $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub2, nKey2) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    let ringTknStr = "a0b1c2d3e4f5a6b7c8d9e0f1a2b3c4d5" :: ByteString
        tkn = DeviceToken PPApnsTest "abcd"
    withAPNSMockServer $ \apns ->
      ntfTest t $ \nh ->
        smpTest2 t msType $ \rh sh -> do
          ((sId, rId, rKey, _), nIdRing, _) <- createNtfQueueNKEY rh sPub nPub
          ((sId2, rId2, rKey2, _), nIdMsg, _) <- createNtfQueueNKEY rh sPub nPub2
          let sendAndAck sndId rcvId rcvKey corrId msg = do
                Resp _ _ OK <- signSendRecv sh sKey (corrId, sndId, _SEND' msg)
                Resp "" _ (MSG RcvMessage {msgId}) <- tGet1 rh
                Resp "ack" _ OK <- signSendRecv rh rcvKey ("ack", rcvId, ACK msgId)
                pure ()
          (tknKey, _, tId) <- verifiedToken nh apns "abcd"
          RespNtf "1" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("1", tId, TRNG $ RTOSet $ RingToken ringTknStr)
          RespNtf "2" NoEntity (NRSubId ringSubId) <- signSendRecvNtf nh tknKey ("2", NoEntity, RNEW $ NewNtfSub tId (SMPQueueNtf ringServer nIdRing) nKey)
          RespNtf "3" NoEntity (NRSubId msgSubId) <- signSendRecvNtf nh tknKey ("3", NoEntity, SNEW $ NewNtfSub tId (SMPQueueNtf ringServer nIdMsg) nKey2)
          waitSubActive nh tknKey ringSubId
          waitSubActive nh tknKey msgSubId
          wal <- ntfWalInspector
          ringRecords <- withRowsLocked tId ringSubId $ do
            start <- walInsertLsn
            sendAndAck sId rId rKey "4" "ring"
            (isJust <$> timeout 5000000 (getMockRing apns ringTknStr)) `shouldReturn` True
            threadDelay 500000
            walRecords start =<< walInsertLsn
          putStrLn $ "    WAL records across the ring: " <> show (map (\(rm, rt, _) -> rm <> "/" <> rt) ringRecords)
          filter (touchesNtfTables wal) ringRecords `shouldBe` []
          withRowsLocked tId msgSubId $ do
            sendAndAck sId2 rId2 rKey2 "5" "message"
            (isNothing <$> timeout 2000000 (getMockNotification apns tkn)) `shouldReturn` True
          (isJust <$> timeout 5000000 (getMockNotification apns tkn)) `shouldReturn` True
          start <- walInsertLsn
          sendAndAck sId2 rId2 rKey2 "6" "message 2"
          (isJust <$> timeout 5000000 (getMockNotification apns tkn)) `shouldReturn` True
          threadDelay 500000
          msgRecords <- walRecords start =<< walInsertLsn
          filter (touchesNtfTables wal) msgRecords `shouldNotBe` []
          pure ()

testRingNotLate :: (ASrvTransport, AStoreType) -> Spec
testRingNotLate (ATransport (t :: TProxy c 'TServer), msType) =
  it "should not send a ring again once its request was answered, nor push a ring older than its limit when the worker takes it" $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    let ringTknStr = "0f1e2d3c4b5a69788796a5b4c3d2e1f0" :: ByteString
    withAPNSMockServer $ \apns@APNSMockServer {ringResponses} ->
      withNtfServerCfg (ringLimitsCfg noLimits {ringMaxAge = 1} $ ATransport t) $ \_ ->
        testNtfClient $ \(nh :: THandleNTF c 'TClient) ->
          smpTest2 t msType $ \rh sh -> do
            ((sId, rId, rKey, _), nId, _) <- createNtfQueueNKEY rh sPub nPub
            (tknKey, _, tId) <- verifiedToken nh apns "abcd"
            RespNtf "1" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("1", tId, TRNG $ RTOSet $ RingToken ringTknStr)
            RespNtf "2" NoEntity (NRSubId ringSubId) <- signSendRecvNtf nh tknKey ("2", NoEntity, RNEW $ NewNtfSub tId (SMPQueueNtf ringServer nId) nKey)
            waitSubActive nh tknKey ringSubId
            let ring corrId = do
                  Resp _ _ OK <- signSendRecv sh sKey (corrId, sId, _SEND' "ring")
                  Resp "" _ (MSG RcvMessage {msgId}) <- tGet1 rh
                  Resp "ack" _ OK <- signSendRecv rh rKey ("ack", rId, ACK msgId)
                  pure ()
            (_, lateLog) <- withLogLines "tests/tmp/ntf-ring-late.log" $ do
              atomically $ TM.insert ringTknStr (APNSRespError N.serviceUnavailable503 "ServiceUnavailable") ringResponses
              ring "3"
              _ <- getMockRing apns ringTknStr
              (isNothing <$> timeout 2000000 (getMockRing apns ringTknStr)) `shouldReturn` True
              atomically $ TM.insert ringTknStr (APNSRespDelay 4000000 APNSRespOk) ringResponses
              ring "4"
              _ <- getMockRing apns ringTknStr
              atomically $ TM.delete ringTknStr ringResponses
              ring "5"
              (isNothing <$> timeout 6000000 (getMockRing apns ringTknStr)) `shouldReturn` True
              ring "6"
              (isJust <$> timeout 3000000 (getMockRing apns ringTknStr)) `shouldReturn` True
            ringLogLines ringTknStr lateLog `shouldBe` []
            RespNtf "7" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("7", tId, TRNG RTOGet)
            pure ()

testRingKeptNoticesDropped :: (ASrvTransport, AStoreType) -> Spec
testRingKeptNoticesDropped (ATransport (t :: TProxy c 'TServer), msType) =
  it "should not push a ring notice the relay kept while the server was down, and push the rings after the quiet window" $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    let ringTknStr = "1a2b3c4d5e6f708192a3b4c5d6e7f809" :: ByteString
        quietCfg = ringLimitsCfg noLimits {resubscribedQuiet = 3} $ ATransport t
    withAPNSMockServer $ \apns ->
      smpTest2 t msType $ \rh sh -> do
        ((sId, rId, rKey, _), nId, _) <- createNtfQueueNKEY rh sPub nPub
        let ring corrId = do
              Resp _ _ OK <- signSendRecv sh sKey (corrId, sId, _SEND' "ring")
              Resp "" _ (MSG RcvMessage {msgId}) <- tGet1 rh
              Resp "ack" _ OK <- signSendRecv rh rKey ("ack", rId, ACK msgId)
              pure ()
        (tknKey, tId, ringSubId) <- withNtfServerCfg quietCfg $ \_ ->
          testNtfClient $ \(nh :: THandleNTF c 'TClient) -> do
            (tknKey, _, tId) <- verifiedToken nh apns "abcd"
            RespNtf "1" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("1", tId, TRNG $ RTOSet $ RingToken ringTknStr)
            RespNtf "2" NoEntity (NRSubId ringSubId) <- signSendRecvNtf nh tknKey ("2", NoEntity, RNEW $ NewNtfSub tId (SMPQueueNtf ringServer nId) nKey)
            waitSubActive nh tknKey ringSubId
            threadDelay 3500000
            ring "3"
            (isJust <$> timeout 3000000 (getMockRing apns ringTknStr)) `shouldReturn` True
            pure (tknKey, tId, ringSubId)
        ring "kept"
        threadDelay 500000
        withNtfServerCfg quietCfg $ \_ ->
          testNtfClient $ \(nh :: THandleNTF c 'TClient) -> do
            (isNothing <$> timeout 2500000 (getMockRing apns ringTknStr)) `shouldReturn` True
            waitSubActive nh tknKey ringSubId
            threadDelay 3000000
            ring "4"
            (isJust <$> timeout 3000000 (getMockRing apns ringTknStr)) `shouldReturn` True
            RespNtf "5" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("5", tId, TRNG RTOGet)
            pure ()

testRingNewSubscriptionQuiet :: (ASrvTransport, AStoreType) -> Spec
testRingNewSubscriptionQuiet (ATransport (t :: TProxy c 'TServer), msType) =
  it "should not push a ring notice the relay kept before the ring subscription was made, and push the rings after the quiet window" $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub2, nKey2) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    let ringTknStr = "9a8b7c6d5e4f30211203f4e5d6c7b8a9" :: ByteString
    withAPNSMockServer $ \apns ->
      withNtfServerCfg (ringLimitsCfg noLimits {resubscribedQuiet = 3} $ ATransport t) $ \_ ->
        testNtfClient $ \(nh :: THandleNTF c 'TClient) ->
          smpTest2 t msType $ \rh sh -> do
            ((sId, rId, rKey, _), nIdRing, _) <- createNtfQueueNKEY rh sPub nPub
            (_, nIdMsg, _) <- createNtfQueueNKEY rh sPub nPub2
            let ring corrId = do
                  Resp _ _ OK <- signSendRecv sh sKey (corrId, sId, _SEND' "ring")
                  Resp "" _ (MSG RcvMessage {msgId}) <- tGet1 rh
                  Resp "ack" _ OK <- signSendRecv rh rKey ("ack", rId, ACK msgId)
                  pure ()
            (tknKey, _, tId) <- verifiedToken nh apns "abcd"
            RespNtf "1" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("1", tId, TRNG $ RTOSet $ RingToken ringTknStr)
            RespNtf "2" NoEntity (NRSubId msgSubId) <- signSendRecvNtf nh tknKey ("2", NoEntity, SNEW $ NewNtfSub tId (SMPQueueNtf ringServer nIdMsg) nKey2)
            waitSubActive nh tknKey msgSubId
            threadDelay 3500000
            ring "kept"
            RespNtf "3" NoEntity (NRSubId ringSubId) <- signSendRecvNtf nh tknKey ("3", NoEntity, RNEW $ NewNtfSub tId (SMPQueueNtf ringServer nIdRing) nKey)
            waitSubActive nh tknKey ringSubId
            (isNothing <$> timeout 2000000 (getMockRing apns ringTknStr)) `shouldReturn` True
            threadDelay 2500000
            ring "4"
            (isJust <$> timeout 3000000 (getMockRing apns ringTknStr)) `shouldReturn` True
            pure ()

testRingRelayWindowNotKept :: (ASrvTransport, AStoreType) -> Bool -> Spec
testRingRelayWindowNotKept (ATransport (t :: TProxy c 'TServer), msType) asService =
  it ("should end a relay's quiet window after its reconnection while other queues are being subscribed, and push a ring after it" <> kind) $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPubMsg, nKeyMsg) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    otherKeys <- replicateM 6 $ atomically $ C.generateAuthKeyPair C.SEd25519 g
    let ringTknStr = "5e6f708192a3b4c5d6e7f8091a2b3c4d" :: ByteString
        tkn = DeviceToken PPApnsTest "abcd"
        quietCfg = (ringLimitsCfg noLimits {resubscribedQuiet = 3} $ ATransport t) {useServiceCreds = asService}
    withAPNSMockServer $ \apns ->
      withNtfServerCfg quietCfg $ \_ ->
        testNtfClient $ \(nh :: THandleNTF c 'TClient) -> do
          (tknKey, _, tId) <- verifiedToken nh apns "abcd"
          RespNtf "1" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh tknKey ("1", tId, TRNG $ RTOSet $ RingToken ringTknStr)
          (sIdRing, sIdMsg, otherQueues) <- withSmpServerOn (ATransport t, msType) testPort $
            testSMPClient $ \(rh :: THandleSMP c 'TClient) -> testSMPClient $ \(sh :: THandleSMP c 'TClient) -> do
              ((sIdRing, rIdRing, rKeyRing, _), nIdRing, _) <- createNtfQueueNKEY rh sPub nPub
              ((sIdMsg, _, _, _), nIdMsg, _) <- createNtfQueueNKEY rh sPub nPubMsg
              otherQueues <- forM otherKeys $ \(pub, key) -> (\(_, nId, _) -> (nId, key)) <$> createNtfQueueNKEY rh sPub pub
              RespNtf "2" NoEntity (NRSubId ringSubId) <- signSendRecvNtf nh tknKey ("2", NoEntity, RNEW $ NewNtfSub tId (SMPQueueNtf ringServer nIdRing) nKey)
              RespNtf "3" NoEntity (NRSubId msgSubId) <- signSendRecvNtf nh tknKey ("3", NoEntity, SNEW $ NewNtfSub tId (SMPQueueNtf ringServer nIdMsg) nKeyMsg)
              waitSubActive nh tknKey ringSubId
              waitSubActive nh tknKey msgSubId
              threadDelay 3500000
              Resp _ _ OK <- signSendRecv sh sKey ("4", sIdRing, _SEND' "ring")
              Resp "" _ (MSG RcvMessage {msgId}) <- tGet1 rh
              Resp "ack" _ OK <- signSendRecv rh rKeyRing ("ack", rIdRing, ACK msgId)
              (isJust <$> timeout 3000000 (getMockRing apns ringTknStr)) `shouldReturn` True
              pure (sIdRing, sIdMsg, otherQueues)
          withSmpServerOn (ATransport t, msType) testPort $
            testSMPClient $ \(sh :: THandleSMP c 'TClient) -> do
              Resp _ _ OK <- signSendRecv sh sKey ("5", sIdMsg, _SEND' "after the restart")
              (isJust <$> timeout 10000000 (getMockNotification apns tkn)) `shouldReturn` True
              resubscribed <- getCurrentTime
              let at s = do
                    d <- diffUTCTime (addUTCTime s resubscribed) <$> getCurrentTime
                    when (d > 0) $ threadDelay $ round (d * 1000000)
                  ring corrId = do
                    Resp _ _ OK <- signSendRecv sh sKey (corrId, sIdRing, _SEND' "ring")
                    pure ()
              ring "6"
              forM_ (zip [0 :: Int ..] otherQueues) $ \(i, (nId, key)) -> do
                at $ 0.4 + 0.8 * fromIntegral i
                RespNtf _ NoEntity (NRSubId _) <- signSendRecvNtf nh tknKey (B.pack $ "o" <> show i, NoEntity, SNEW $ NewNtfSub tId (SMPQueueNtf ringServer nId) key)
                pure ()
              (isNothing <$> timeout 100000 (getMockRing apns ringTknStr)) `shouldReturn` True
              at 4.6
              ring "7"
              (isJust <$> timeout 3000000 (getMockRing apns ringTknStr)) `shouldReturn` True
  where
    kind = if asService then " (service subscription)" else " (queue subscriptions)"

testRingTopicDisallowed :: (ASrvTransport, AStoreType) -> Spec
testRingTopicDisallowed (ATransport (t :: TProxy c 'TServer), msType) =
  it "should hold every PushKit token of the provider while APNs refuses the VoIP topic, clear none, read it back as DISALLOWED, and ring again once APNs accepts a ring" $ do
    g <- C.newRandom
    (sPub, sKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    (nPub2, nKey2) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    let ringA = "aaaa0000bbbb1111cccc2222dddd3333" :: ByteString
        ringB = "eeee4444ffff5555aaaa6666bbbb7777" :: ByteString
    withAPNSMockServer $ \apns@APNSMockServer {ringResponses} ->
      withNtfServerCfg (ringLimitsCfg noLimits {disallowedCheckInterval = 2} $ ATransport t) $ \_ ->
        testNtfClient $ \(nh :: THandleNTF c 'TClient) ->
          smpTest2 t msType $ \rh sh -> do
            ((sIdA, rIdA, rKeyA, _), nIdA, _) <- createNtfQueueNKEY rh sPub nPub
            ((sIdB, rIdB, rKeyB, _), nIdB, _) <- createNtfQueueNKEY rh sPub nPub2
            (keyA, _, tA) <- verifiedToken nh apns "abcd"
            (keyB, _, tB) <- verifiedToken nh apns "efgh"
            RespNtf "1" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh keyA ("1", tA, TRNG $ RTOSet $ RingToken ringA)
            RespNtf "2" _ (NRRingTkn RTSActive) <- signSendRecvNtf nh keyB ("2", tB, TRNG $ RTOSet $ RingToken ringB)
            RespNtf "3" NoEntity (NRSubId subA) <- signSendRecvNtf nh keyA ("3", NoEntity, RNEW $ NewNtfSub tA (SMPQueueNtf ringServer nIdA) nKey)
            RespNtf "4" NoEntity (NRSubId subB) <- signSendRecvNtf nh keyB ("4", NoEntity, RNEW $ NewNtfSub tB (SMPQueueNtf ringServer nIdB) nKey2)
            waitSubActive nh keyA subA
            waitSubActive nh keyB subB
            let ring sndId rcvId rcvKey = do
                  Resp _ _ OK <- signSendRecv sh sKey ("r", sndId, _SEND' "ring")
                  Resp "" _ (MSG RcvMessage {msgId}) <- tGet1 rh
                  Resp "ack" _ OK <- signSendRecv rh rcvKey ("ack", rcvId, ACK msgId)
                  pure ()
                readBack key tId expected n = do
                  RespNtf "g" _ (NRRingTkn st) <- signSendRecvNtf nh key ("g", tId, TRNG RTOGet)
                  if st == expected || n == (0 :: Int) then pure st else threadDelay 100000 >> readBack key tId expected (n - 1)
                disallowed = RTSInvalid RIRTopicDisallowed
            (_, disallowedLog) <- withLogLines "tests/tmp/ntf-ring-disallowed.log" $ do
              atomically $ TM.insert ringA (APNSRespError N.badRequest400 "TopicDisallowed") ringResponses
              ring sIdA rIdA rKeyA
              _ <- getMockRing apns ringA
              readBack keyA tA disallowed 30 `shouldReturn` disallowed
              readBack keyB tB disallowed 0 `shouldReturn` disallowed
              ring sIdB rIdB rKeyB
              (isNothing <$> timeout 1000000 (getMockRing apns ringB)) `shouldReturn` True
              RespNtf "5" _ (NRRingTkn st5) <- signSendRecvNtf nh keyB ("5", tB, TRNG $ RTOSet $ RingToken ringB)
              st5 `shouldBe` disallowed
              ringTokenStatus tA `shouldReturn` (False, Nothing)
              ringTokenStatus tB `shouldReturn` (False, Nothing)
              atomically $ TM.delete ringA ringResponses
              threadDelay 2000000
              ring sIdB rIdB rKeyB
              (isJust <$> timeout 3000000 (getMockRing apns ringB)) `shouldReturn` True
              readBack keyA tA RTSActive 30 `shouldReturn` RTSActive
              readBack keyB tB RTSActive 0 `shouldReturn` RTSActive
              ring sIdA rIdA rKeyA
              (isJust <$> timeout 3000000 (getMockRing apns ringA)) `shouldReturn` True
            ringLogLines ringA disallowedLog `shouldBe` []
            ringLogLines ringB disallowedLog `shouldBe` []
            lastNtfsCount Nothing `shouldReturn` 0
            pure ()

testRingStoreLogLines :: Spec
testRingStoreLogLines =
  it "should name no queue in the log line of a subscription insert the database refuses" $ do
    g <- C.newRandom
    (_, nKey) <- atomically $ C.generateAuthKeyPair C.SEd25519 g
    st <- newNtfDbStore ntfTestDBCfg
    flip E.finally (closeNtfDbStore st) $ do
      let tknId = EntityId "tknRing1"
          nIdStr = "nidRing1" :: ByteString
          sub subId = mkNtfSubRec (EntityId subId) True (NewNtfSub tknId (SMPQueueNtf ringServer $ EntityId nIdStr) nKey)
      withPostgresNtfDb $ \db ->
        void $
          PSQL.execute
            db
            "INSERT INTO ntf_server.tokens (token_id, push_provider, push_provider_token, status, verify_key, dh_priv_key, dh_secret, reg_code, cron_interval) VALUES (?, 'apns_test', 'abcd', 'ACTIVE', '\\x00', '\\x00', '\\x00', '\\x00', 0)"
            (PSQL.Only $ PSQL.Binary $ unEntityId tknId)
      Right (_, True) <- addNtfSubscription st $ sub "subRing1"
      (r, dupLog) <- withLogLines "tests/tmp/ntf-ring-dup.log" $ addNtfSubscription st $ sub "subRing2"
      isLeft r `shouldBe` True
      length (filter ("STORE: addNtfSubscription, withDB, " `B.isInfixOf`) dupLog) `shouldBe` 1
      filter (\l -> any (`B.isInfixOf` l) [nIdStr, convertToBase Base16 nIdStr, "already exists"]) dupLog `shouldBe` []
