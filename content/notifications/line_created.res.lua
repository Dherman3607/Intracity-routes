-- Notification type "intracity route created", same layout as the game's own types
-- (::/game_mechanics/notifications/types/*.res). The game finds every resource of type
-- "notification"; the matching .script file builds what the pop-up shows.
function data()
	return {
		type = "notification",
		data = {
			guiType = "Info",
			label = "Intracity Routes: route created",
			initiallyIgnoredType = false,
		},
	}
end
