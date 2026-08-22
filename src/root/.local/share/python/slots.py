#!/usr/bin/env python3

import argparse
import os
import sys
from typing import NamedTuple


class SubIDRange(NamedTuple):
    owner: str
    start: int
    count: int


def parse_group(content: list[str]) -> list[SubIDRange]:
    group_assignments = []

    for line in content:
        split = line.strip().split(":")

        if len(split) != 3:
            print(
                "The following line in either subgid or subuid is invalid: "
                + line.strip()
            )
            continue

        group_assignments.append(SubIDRange(split[0], int(split[1]), int(split[2])))

    return group_assignments


def get_groups() -> list[SubIDRange]:
    ids: list[SubIDRange] = []

    with open("/etc/subgid", "r") as f:
        ids.extend(parse_group(f.readlines()))

    with open("/etc/subuid", "r") as f:
        ids.extend(parse_group(f.readlines()))

    return ids


def get_highest_id_in_range(
    groups: list[SubIDRange], floor: int, ceiling: int
) -> SubIDRange | None:
    return max(
        (group for group in groups if group.start < ceiling and group.start >= floor),
        default=None,
    )


def find(floor: int, range: int, count: int) -> int:
    ceiling = floor + range * count
    groups = get_groups()
    highest_group = get_highest_id_in_range(groups, floor, ceiling)

    id = floor

    if highest_group == None:
        return id

    last_occupied_id = highest_group.start + highest_group.count - 1
    id = last_occupied_id - (last_occupied_id % range) + range

    if id + range > ceiling:
        return -1

    return id


def print_find_result(floor: int, range: int, count: int):
    slot_start = find(id_floor, id_range, id_count)
    print(slot_start, end="")
    print("-", end="")
    print(slot_start + range - 1, end="")


def print_slots(page: int, page_size: int, id_floor: int, id_range: int, id_count: int):
    if page < 1:
        print("The page number must be greater than zero.", file=sys.stderr)
        sys.exit(1)

    print(f"Page: {page}\n")

    print(f"| {'Index':>5} | {'Start':>12} | {'End':>12} |")

    start_idx = (page - 1) * page_size
    range_warned = False

    for i in range(page_size):
        idx = start_idx + i

        start_id = id_floor + (idx * id_range)
        end_id = start_id + id_range - 1

        # Range validation
        if idx >= id_count and not range_warned:
            print("Warning: Starting from here, the ids are out of the defined range.")
            range_warned = True

        print(f"| {idx:>5} | {start_id:>12} | {end_id:>12} |")


if __name__ == "__main__":
    id_floor = int(os.getenv("ID_FLOOR", str(0x27000000)))
    id_range = int(os.getenv("ID_RANGE", str(0x00010000)))
    id_count = int(os.getenv("ID_COUNT", str(0x00000100)))

    root_parser = argparse.ArgumentParser(description="Podman slot manager.")

    subparsers = root_parser.add_subparsers()

    print_parser = subparsers.add_parser("print")
    print_parser.add_argument(
        "--page", type=int, default=1, help="The page number to display (default: 1)"
    )
    print_parser.add_argument(
        "--page-size",
        type=int,
        default=16,
        help="The number of slots per page (default: 16)",
    )
    print_parser.set_defaults(
        func=lambda args: print_slots(
            args.page, args.page_size, id_floor, id_range, id_count
        )
    )

    find_parser = subparsers.add_parser("find")
    find_parser.set_defaults(
        func=lambda _args: print_find_result(id_floor, id_range, id_count)
    )

    args = root_parser.parse_args()

    try:
        func = args.func
    except AttributeError:
        root_parser.error("too few arguments")

    func(args)
