package dev.relhub.market

import android.app.Application

/**
 * Process-wide singletons. The market keeps no server-side session: reads are
 * open, so the app only needs an HTTP client, the pinned keys and the download
 * directory.
 */
class MarketApp : Application()
