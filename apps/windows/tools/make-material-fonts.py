#!/usr/bin/env python3
"""Build the desktop's static typefaces with fonttools (offline)."""
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

FONTS = Path(__file__).resolve().parents[1] / "assets" / "fonts"


def use_tabular_digits(font):
    """Iced 0.14 cannot select OpenType features on a text run."""
    layout = font["GSUB"].table
    feature = next(f for f in layout.FeatureList.FeatureRecord if f.FeatureTag == "tnum")
    for lookup in feature.Feature.LookupListIndex:
        for table in layout.LookupList.Lookup[lookup].SubTable:
            replacements = getattr(table, "ExtSubTable", table).mapping
            for cmap in font["cmap"].tables:
                if cmap.isUnicode():
                    for cp in range(ord("0"), ord("9") + 1):
                        glyph = cmap.cmap.get(cp)
                        if glyph in replacements:
                            cmap.cmap[cp] = replacements[glyph]


def compact_ui_face(font):
    options = subset.Options()
    options.layout_features = ["*"]
    options.name_IDs = ["*"]
    options.name_legacy = True
    options.name_languages = ["*"]
    sub = subset.Subsetter(options=options)
    sub.populate(unicodes=(
        list(range(0x250)) + list(range(0x400, 0x530)) + list(range(0x2000, 0x2200))
    ))
    sub.subset(font)


def build(label, weight, optical):
    font = TTFont(FONTS / "GoogleSans-Variable.ttf", recalcTimestamp=False)
    coverage = set(font.getBestCmap())
    # One regular face retains all scripts used in imported names.
    if label != "Regular":
        compact_ui_face(font)
    instantiateVariableFont(
        font, {"opsz": optical, "wght": weight, "GRAD": 0}, inplace=True
    )
    family = "iDRUG Material Sans"
    values = {
        1: family, 2: label, 4: f"{family} {label}",
        6: f"iDRUGMaterialSans-{label}", 16: family, 17: label,
    }
    for record in font["name"].names:
        if record.nameID in values:
            record.string = values[record.nameID].encode(record.getEncoding())
    use_tabular_digits(font)
    if "fvar" in font or (label == "Regular" and set(font.getBestCmap()) != coverage):
        raise ValueError(f"{label} failed static coverage check")
    font.save(FONTS / f"MaterialSans-{label}.ttf")
    print(label, weight, optical, len(font.getBestCmap()))


if __name__ == "__main__":
    for face in [("Regular", 400, 17), ("Medium", 500, 18), ("Semibold", 600, 17)]:
        build(*face)
