{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE GADTs #-}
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

import Control.Concurrent (threadDelay)
import qualified Control.Exception as E
import Control.Monad (forM_, void)
import qualified Data.Aeson as J
import qualified Data.Aeson.Types as JT
import Data.Bifunctor (first)
import Data.ByteArray.Encoding (Base (Base16), convertToBase)
import qualified Data.ByteString.Base64.URL as U
import Data.ByteString.Char8 (ByteString)
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as LB
import Data.List (isInfixOf)
import Data.List.NonEmpty (NonEmpty (..))
import qualified Data.List.NonEmpty as L
import Data.Maybe (isJust, isNothing)
import Data.Text.Encoding (encodeUtf8)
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
import Simplex.Messaging.Notifications.Server.Env (NtfServerConfig (..))
import Simplex.Messaging.Notifications.Server.Push.APNS
import Simplex.Messaging.Notifications.Server.Store.Types (NtfTknRec (..))
import Simplex.Messaging.Notifications.Transport (THandleNTF)
import Simplex.Messaging.Parsers (parse, parseAll)
import Simplex.Messaging.Protocol hiding (notification)
import Simplex.Messaging.Server.Env.STM (AStoreType)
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

ntfSyntaxTests :: ASrvTransport -> Spec
ntfSyntaxTests (ATransport t) = do
  it "unknown command" $ ("", "abcd", "1234", ('H', 'E', 'L', 'L', 'O')) >#> ("", "abcd", "1234", NRErr $ CMD UNKNOWN)
  describe "NEW" $ do
    it "no parameters" $ (sampleSig, "bcda", "", TNEW_) >#> ("", "bcda", "", NRErr $ CMD SYNTAX)
    it "many parameters" $ (sampleSig, "cdab", "", (TNEW_, (' ', '\x01', 'A'), ('T', 'A', 'T', "abcd" :: ByteString), samplePubKey, sampleDhPubKey)) >#> ("", "cdab", "", NRErr $ CMD SYNTAX)
    it "no signature" $ ("", "dabc", "", (TNEW_, ' ', ('T', 'A', 'T', "abcd" :: ByteString), samplePubKey, sampleDhPubKey)) >#> ("", "dabc", "", NRErr $ CMD NO_AUTH)
    it "token ID" $ (sampleSig, "abcd", "12345678", (TNEW_, ' ', ('T', 'A', 'T', "abcd" :: ByteString), samplePubKey, sampleDhPubKey)) >#> ("", "abcd", "12345678", NRErr $ CMD HAS_AUTH)
  where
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
