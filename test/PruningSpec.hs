module PruningSpec (spec) where

import ChainFollower.Backend
    ( Init (..)
    , liftInit
    )
import ChainFollower.Rollbacks.Column (RollbackCol)
import ChainFollower.Rollbacks.Store qualified as Rollbacks
import ChainFollower.Rollbacks.Types
    ( RollbackPoint (..)
    )
import ChainFollower.Runner
    ( Phase (..)
    , processBlock
    )
import Composed (ComposedInv, composedInit)
import Control.Monad (foldM, foldM_, forM_)
import Control.Monad.Trans.Class (lift)
import Control.Tracer (nullTracer)
import Data.Function (fix)
import Data.List (sort)
import Database.KV.Cursor
    ( Entry (..)
    , firstEntry
    , nextEntry
    )
import Database.KV.Transaction
    ( GCompare
    , Transaction
    , delete
    , iterating
    , mapColumns
    )
import Database.RocksDB (BatchOp, ColumnFamily)
import System.CPUTime (getCPUTime)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
    ( Spec
    , describe
    , it
    , shouldBe
    , shouldSatisfy
    )
import Test.Hspec.QuickCheck (modifyMaxSuccess)
import Test.QuickCheck
    ( Gen
    , Property
    , checkCoverage
    , choose
    , cover
    , forAll
    , frequency
    , property
    , shuffle
    )
import TutorialDB
    ( AllCols (..)
    , MemRunTx
    , RunTx
    , mkBlock
    , withPersistentDB
    , withTempDB
    )
import Types (Block)

-- | The backend lifted into the full column type.
backend
    :: Init
        IO
        (Transaction IO cf AllCols op)
        Block
        ComposedInv
        Int
backend = liftInit (mapColumns InBackend) composedInit

-- | The runner phase over the RocksDB backend.
type RocksPhase =
    Phase IO ColumnFamily AllCols BatchOp Block ComposedInv Int

{- | Slot of the first restored block. Keys are stored as
decimal text, so every slot of a run has the same number of
digits to keep text order equal to numeric order.
-}
firstSlot :: Int
firstSlot = 1000000

-- | Process one block at a slot with the stability window @k@.
step
    :: RunTx ColumnFamily BatchOp
    -> Int
    -> Bool
    -> RocksPhase
    -> Int
    -> IO RocksPhase
step runTx k withinWindow phase slot =
    processBlock
        nullTracer
        withinWindow
        runTx
        Rollbacks
        k
        slot
        (mkBlock slot)
        phase

{- | Restore @restored@ blocks from 'firstSlot', cross into the
window on the next slot and return the phase after that first
followed block, with its slot.
-}
restoreAndCross
    :: RunTx ColumnFamily BatchOp
    -> Int
    -> Int
    -> IO (RocksPhase, Int)
restoreAndCross runTx k restored = do
    runTx $
        Rollbacks.armageddonSetup Rollbacks firstSlot Nothing
    restoring <- start backend
    restoredPhase <-
        foldM
            (step runTx k False)
            (InRestoration restoring)
            [firstSlot .. firstSlot + restored - 1]
    let transition = firstSlot + restored
    crossed <- step runTx k True restoredPhase transition
    pure (crossed, transition)

-- | Slots of the points stored in the rollback column.
storedSlots :: RunTx ColumnFamily BatchOp -> IO [Int]
storedSlots runTx =
    fmap fst <$> runTx (Rollbacks.queryHistory Rollbacks)

{- | Stability window of the cost test: @k + 1@ points are
kept.
-}
windowK :: Int
windowK = 5

{- | Blocks restored before the transition in the long
restoration.
-}
longRestoration :: Int
longRestoration = 60000

-- | Blocks restored before the transition in the short one.
shortRestoration :: Int
shortRestoration = 10

{- | Followed blocks whose total processor time is measured,
after the window has been filled and pruning has begun.
-}
measuredBlocks :: Int
measuredBlocks = 50

{- | Largest accepted ratio of the processor time spent on the
measured blocks after the long restoration to the time spent
after the short one.
-}
costRatioBound :: Double
costRatioBound = 3

{- | Restore @restored@ blocks, cross into the window, follow
more than @windowK + 1@ blocks and return the processor time in
seconds spent on the last 'measuredBlocks' of them.
-}
followedCost :: Int -> IO Double
followedCost restored =
    withSystemTempDirectory "pruning-cost" $ \dir ->
        withPersistentDB dir $ \runTx -> do
            (crossed, transition) <-
                restoreAndCross runTx windowK restored
            let follow = step runTx windowK False
                warmUp =
                    [transition + 1 .. transition + windowK + 1]
                measured =
                    [ transition + windowK + 2
                    .. transition + windowK + 1 + measuredBlocks
                    ]
            warmed <- foldM follow crossed warmUp
            before <- getCPUTime
            foldM_ follow warmed measured
            after <- getCPUTime
            pure (fromIntegral (after - before) / 1e12)

{- | Restore @restored@ blocks and cross into the window, so the
column holds one point above @restored@ deleted keys, then prune
that one point with a negative maximum, 'negativeRounds' times,
storing a new point between rounds. Returns the processor time in
seconds spent in the pruning transactions.
-}
negativeMaximumCost :: Int -> IO Double
negativeMaximumCost restored =
    withSystemTempDirectory "pruning-negative" $ \dir ->
        withPersistentDB dir $ \runTx -> do
            (_, transition) <- restoreAndCross runTx windowK restored
            let prune =
                    runTx $ Rollbacks.pruneExcess Rollbacks 1 (-1)
                round' slot = do
                    before <- getCPUTime
                    _ <- prune
                    after <- getCPUTime
                    runTx $
                        Rollbacks.storeRollbackPoint
                            Rollbacks
                            slot
                            emptyPoint
                    pure (after - before)
            spent <-
                mapM
                    round'
                    [transition + 1 .. transition + negativeRounds]
            pure (fromIntegral (sum spent) / 1e12)

-- | Pruning rounds of the negative-maximum cost test.
negativeRounds :: Int
negativeRounds = 40

{- | Blocks restored before the transition in the negative-maximum
cost test.
-}
negativeRestoration :: Int
negativeRestoration = 20000

{- | Processor time below which the negative-maximum cost is
compared as if it were this, so that a very quick short run does
not make the ratio meaningless.
-}
negativeFloor :: Double
negativeFloor = 1e-2

{- | Follow blocks after a restoration and return, after each
followed block, the slots of all points followed so far with
the slots the column holds.
-}
followedColumns :: Int -> IO [([Int], [Int])]
followedColumns k =
    withSystemTempDirectory "pruning-order" $ \dir ->
        withPersistentDB dir $ \runTx -> do
            (crossed, transition) <- restoreAndCross runTx k 3
            first' <- storedSlots runTx
            let following = [transition + 1 .. transition + 8]
            (_, rest) <-
                foldM
                    ( \(phase, acc) slot -> do
                        next <- step runTx k False phase slot
                        held <- storedSlots runTx
                        pure
                            ( next
                            , acc
                                <> [([transition .. slot], held)]
                            )
                    )
                    (crossed, [])
                    following
            pure (([transition], first') : rest)

{- | The forward walk @pruneExcess@ had before it walked from
the newest point: reference for the same-result property.
-}
forwardPruneExcess
    :: (Ord key, Monad m, GCompare t)
    => RollbackCol t key inv meta
    -> Int
    -> Int
    -> Transaction m cf t op Int
forwardPruneExcess col count maxKeep =
    let excess = count - maxKeep
    in  if excess <= 0
            then pure 0
            else iterating col $ do
                me <- firstEntry
                ($ (me, 0 :: Int)) $
                    fix $ \go -> \case
                        (Nothing, n) -> pure n
                        (_, n) | n >= excess -> pure n
                        (Just Entry{entryKey}, n) -> do
                            lift $ delete col entryKey
                            next <- nextEntry
                            go (next, n + 1)

-- | Stored points, ascending, and the maximum to keep.
data PruningCase = PruningCase
    { caseKeys :: [Int]
    -- ^ Stored points, ascending, all of three digits
    , caseMax :: Int
    -- ^ Maximum entries to keep
    }
    deriving stock (Show)

{- | Columns of 0, 1 or up to 40 points, with a maximum to keep
that is often 0 or 1, so empty columns and both signs of the
excess are drawn with real probability.
-}
genPruningCase :: Gen PruningCase
genPruningCase = do
    size <- frequency [(1, pure 0), (1, pure 1), (6, choose (2, 40))]
    keys <- sort . take size <$> shuffle [100 .. 999]
    caseMax <-
        frequency
            [ (2, pure 0)
            , (2, pure 1)
            , (1, pure (-1))
            , (6, choose (0, size + 3))
            ]
    pure PruningCase{caseKeys = keys, caseMax}

emptyPoint :: RollbackPoint ComposedInv Int
emptyPoint = RollbackPoint{rpInverses = [], rpMeta = Nothing}

{- | Store the points, prune with the given count and return
the number pruned with the keys left.
-}
pruneWith
    :: (MemRunTx -> Int -> Int -> IO Int)
    -> PruningCase
    -> Int
    -> IO (Int, [Int])
pruneWith prune PruningCase{caseKeys, caseMax} count =
    withTempDB $ \runTx -> do
        runTx $
            forM_ caseKeys $ \key ->
                Rollbacks.storeRollbackPoint
                    Rollbacks
                    key
                    emptyPoint
        deleted <- prune runTx count caseMax
        left <- runTx $ Rollbacks.queryHistory Rollbacks
        pure (deleted, fst <$> left)

newestWalk
    , forwardWalk
        :: MemRunTx -> Int -> Int -> IO Int
newestWalk runTx count maxKeep =
    runTx $ Rollbacks.pruneExcess Rollbacks count maxKeep
forwardWalk runTx count maxKeep =
    runTx $ forwardPruneExcess Rollbacks count maxKeep

-- | The walk from the newest point deletes what the forward walk does.
sameResult :: PruningCase -> IO ()
sameResult pc = do
    let count = length (caseKeys pc)
    actual <- pruneWith newestWalk pc count
    expected <- pruneWith forwardWalk pc count
    actual `shouldBe` expected

{- | With any count the newest points stay and the number
returned is the number deleted, at most the excess.
-}
keepsNewest :: PruningCase -> Int -> IO ()
keepsNewest pc count = do
    (deleted, left) <- pruneWith newestWalk pc count
    let stored = caseKeys pc
        keep = max 0 (caseMax pc)
        newest = drop (length stored - keep) stored
    newest `shouldSatisfy` all (`elem` left)
    deleted `shouldBe` length stored - length left
    deleted `shouldSatisfy` (<= max 0 (count - caseMax pc))

-- | Fail unless the shapes the properties must reach are drawn.
reaching :: PruningCase -> Int -> Property -> Property
reaching PruningCase{caseKeys, caseMax} count =
    checkCoverage
        . cover 5 (null caseKeys) "empty column"
        . cover 5 (caseMax == 0) "maximum 0"
        . cover 5 (caseMax == 1) "maximum 1"
        . cover 20 (count - caseMax > 0) "excess above 0"
        . cover 5 (count - caseMax <= 0) "excess at most 0"

-- | Fail unless counts above and below the stored number are drawn.
reachingCounts :: PruningCase -> Int -> Property -> Property
reachingCounts PruningCase{caseKeys} count =
    cover 5 (count > length caseKeys) "count above stored"
        . cover 5 (count < length caseKeys) "count below stored"

spec :: Spec
spec = describe "Pruning" $ do
    describe "Cost after a long restoration (RocksDB)" $ do
        it "per followed block stays within a small factor of a short one" $ do
            short <- followedCost shortRestoration
            long <- followedCost longRestoration
            let ratio = long / max short 1e-6
            putStrLn $
                "followed-block cost: short restoration "
                    <> show short
                    <> " s, long restoration "
                    <> show long
                    <> " s, ratio "
                    <> show ratio
            ratio `shouldSatisfy` (< costRatioBound)
        it
            "pruning the only point with a negative maximum stays out of deleted keys"
            $ do
                short <- negativeMaximumCost shortRestoration
                long <- negativeMaximumCost negativeRestoration
                let ratio = long / max short negativeFloor
                putStrLn $
                    "negative-maximum pruning cost: short restoration "
                        <> show short
                        <> " s, long restoration "
                        <> show long
                        <> " s, ratio "
                        <> show ratio
                ratio `shouldSatisfy` (< costRatioBound)

    describe "Result of pruneExcess" $
        modifyMaxSuccess (const 400) $ do
            it "with the stored count deletes what the forward walk deletes" $
                forAll genPruningCase $ \pc ->
                    reaching pc (length (caseKeys pc)) $
                        property (sameResult pc)

            it
                "with any count keeps the newest points and returns the number deleted"
                $ forAll genPruningCase
                $ \pc ->
                    forAll (choose (0, length (caseKeys pc) + 5)) $
                        \count ->
                            reaching pc count $
                                reachingCounts pc count $
                                    property (keepsNewest pc count)

            it "handles empty and single-point columns"
                $ forM_
                    [ PruningCase{caseKeys, caseMax}
                    | caseKeys <- [[], [100]]
                    , caseMax <- [0, 1]
                    ]
                $ \pc -> do
                    sameResult pc
                    forM_ [0, 1, 2, 3] (keepsNewest pc)

    describe "Following after a transition (RocksDB)" $
        forM_ [0, 1, 2] $ \k ->
            it
                ( "keeps exactly the newest "
                    <> show (k + 1)
                    <> " points for k = "
                    <> show k
                )
                $ do
                    columns <- followedColumns k
                    forM_ columns $ \(followed, held) ->
                        held
                            `shouldBe` drop
                                (length followed - (k + 1))
                                followed
