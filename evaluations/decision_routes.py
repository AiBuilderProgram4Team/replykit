from evaluations.benchmark_variants import DecisionPort
from evaluations.openrouter_decision import DECISIONS_PATH, MODEL, _ENDPOINT, _MAX_CHOICES, _PROVIDER_ID
from services.runtime.decision_gateway import ChoiceRoute, DecisionPin


def openrouter_jev_choice_route(port: DecisionPort) -> ChoiceRoute:
    if (port.provider_id, port.model_revision) != (_PROVIDER_ID, MODEL) or port.is_cloud is not True:
        raise ValueError("expected the authorized OpenRouter Jev Choice adapter")
    pin = DecisionPin(_PROVIDER_ID, MODEL, f"{DECISIONS_PATH}:{_ENDPOINT}", is_cloud=True)
    return ChoiceRoute(pin, _MAX_CHOICES, port.decide)
