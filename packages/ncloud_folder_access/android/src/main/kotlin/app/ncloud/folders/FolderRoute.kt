package app.ncloud.folders

internal fun folderRoute(method: String, hasActivity: Boolean): String = when (method) {
    "pick" -> if (hasActivity) "pick" else "headless_picker"
    "pickPhotos" -> if (hasActivity) "pickPhotos" else "headless_picker"
    "conditions" -> "conditions"
    "importFreeBytes", "appVersion" -> method
    "workerNotification" -> "workerNotification"
    "backupNotification" -> "backupNotification"
    "mediaAccess" -> "mediaAccess"
    "mediaRequest" -> if (hasActivity) "mediaRequest" else "headless_picker"
    "mediaList", "mediaExport", "mediaOriginal", "mediaImage", "mediaPlayable" -> "mediaTransfer"
    "mediaThumbnail" -> "mediaThumbnail"
    "mediaTrash" -> if (hasActivity) "mediaTrash" else "headless_picker"
    "mediaFavorite" -> if (hasActivity) "mediaFavorite" else "headless_picker"
    "acquire", "release" -> "lock"
    "list", "export", "stage", "import", "discard", "clearStaging" -> "transfer"
    else -> "unsupported"
}
