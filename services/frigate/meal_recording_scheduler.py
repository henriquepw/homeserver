"""Create a 10-minute Frigate event at each scheduled feeder time."""

import json
import logging
import time
from datetime import datetime
from urllib.error import URLError
from urllib.request import Request, urlopen


logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(message)s",
)

FRIGATE_URL = "http://frigate:5000/api/events/celular/refeicao/create"
MEAL_TIMES = {"07:00", "12:00", "18:00", "23:00"}
DURATION_SECONDS = 600
POLL_SECONDS = 5


def create_meal_event() -> None:
    payload = json.dumps(
        {"duration": DURATION_SECONDS, "include_recording": True}
    ).encode("utf-8")
    request = Request(
        FRIGATE_URL,
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urlopen(request, timeout=15) as response:
        result = response.read().decode("utf-8")
    logging.info("Frigate criou o evento do comedouro: %s", result)


def main() -> None:
    fired_slots: set[str] = set()
    while True:
        now = datetime.now()
        slot = now.strftime("%Y-%m-%d %H:%M")
        if now.strftime("%H:%M") in MEAL_TIMES and slot not in fired_slots:
            # Mark before the request so retries/restarts cannot create duplicates
            # during the same process run.
            fired_slots.add(slot)
            try:
                create_meal_event()
            except (URLError, TimeoutError, OSError) as error:
                logging.error("Falha ao criar evento no Frigate: %s", error)
            if len(fired_slots) > 8:
                today = now.strftime("%Y-%m-%d")
                fired_slots = {item for item in fired_slots if item.startswith(today)}
        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    main()
