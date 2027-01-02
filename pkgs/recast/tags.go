package main

import "slices"

const (
	tagShrink = "shrink"
	tagRarely = "rarely-watched" // only listed for review
	tagKeep   = "keep"
)

// wanted is the level a title's Silo tags ask for. ok is false when the title
// must be left alone. A tag on a show only lists it: seasons are chosen on
// the admin page (season, when set).
func wanted(kind string, tags []string, season Level) (level Level, ok bool) {
	if slices.Contains(tags, tagKeep) {
		return LevelOriginal, false
	}
	if season != LevelOriginal {
		return season, true
	}
	if kind == "movie" && slices.Contains(tags, tagShrink) {
		return LevelSmall, true
	}
	return LevelNormal, true
}
