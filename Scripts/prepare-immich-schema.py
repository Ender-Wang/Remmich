#!/usr/bin/env python3
"""Prepare the schema used by Remmich's generated Swift client."""

import json
import sys


def prepare(document):
    schemas = document["components"]["schemas"]
    # Remmich uses filter/orderBy/cursor, not the deprecated flat search fields.
    # Swift OpenAPI Generator otherwise warns inside its own memberwise init.
    for schema_name in ("MetadataSearchDto", "SmartSearchDto"):
        schema = schemas[schema_name]
        properties = schema["properties"]
        for name in list(properties):
            if properties[name].get("deprecated"):
                if name in schema.get("required", []):
                    raise ValueError(f"Cannot remove required search property: {name}")
                del properties[name]
    # Decode only the search results shared by Immich 3.2 and 4.
    for schema_name, fields in {
        "SearchResponseDto": ("assets",),
        "SearchAssetResponseDto": ("count", "items", "nextCursor"),
    }.items():
        schema = schemas[schema_name]
        schema["properties"] = {name: schema["properties"][name] for name in fields}
        schema["required"] = list(fields)

    # Immich 4 allows null where 3.x returns empty strings.
    for schema_name, fields in {
        "LoginResponseDto": ("name", "profileImagePath"),
        "UserAdminResponseDto": ("name", "profileImagePath", "oauthId"),
        "UserResponseDto": ("name", "profileImagePath"),
        "PartnerResponseDto": ("name", "profileImagePath"),
        "PersonResponseDto": ("name", "thumbnailPath"),
        "AlbumResponseDto": ("description",),
    }.items():
        for field in fields:
            schemas[schema_name]["properties"][field]["nullable"] = True

    # Decode the settings the app consumes, independent of unrelated config
    # fields that vary between Immich server versions.
    config = schemas["UserConfigDto"]
    config["properties"] = {name: config["properties"][name] for name in ("map", "server")}
    config["required"] = ["map"]
    server = schemas["UserConfigServerDto"]
    server["properties"] = {"externalDomain": server["properties"]["externalDomain"]}
    server.pop("required", None)
    return document


if __name__ == "__main__":
    with open(sys.argv[1]) as source:
        document = prepare(json.load(source))
    with open(sys.argv[2], "w") as destination:
        json.dump(document, destination, indent=2, ensure_ascii=False)
        destination.write("\n")
