package com.noop.analytics

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * [SleepStageTotals.editTwinStarts]: an edited sleep row pairs with its re-detected night by overlap when
 * the detected onset drifted. Same cases and expected maps as the Swift `SleepEditTwinTests`, whose
 * outputs these are.
 */
class SleepEditTwinTest {

    @Test
    fun exactStartKeepsItsKey() {
        assertEquals(mapOf(1000L to 1000L),
            SleepStageTotals.editTwinStarts(listOf(1000L to 5000L), listOf(1000L to 5000L)))
    }

    @Test
    fun driftedOnsetPairsByOverlap() {
        assertEquals(mapOf(3_520L to -6_000L),
            SleepStageTotals.editTwinStarts(listOf(3_520L to 34_195L), listOf(-6_000L to 34_195L)))
    }

    @Test
    fun noOverlapStaysManual() {
        assertEquals(mapOf(50_000L to 50_000L),
            SleepStageTotals.editTwinStarts(listOf(50_000L to 53_000L), listOf(0L to 30_000L)))
    }

    @Test
    fun largestOverlapWinsAndEachBlockIsClaimedOnce() {
        assertEquals(mapOf(100L to 0L, 900L to 950L),
            SleepStageTotals.editTwinStarts(listOf(100L to 1_000L, 900L to 2_000L),
                listOf(0L to 950L, 950L to 2_100L)))
    }

    @Test
    fun exactMatchClaimsBeforeAnOverlapCan() {
        assertEquals(mapOf(500L to 500L, 0L to 0L),
            SleepStageTotals.editTwinStarts(listOf(0L to 3_000L, 500L to 2_500L), listOf(500L to 2_500L)))
    }
}
