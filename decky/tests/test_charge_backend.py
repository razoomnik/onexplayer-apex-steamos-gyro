import asyncio
import importlib.util
import logging
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import AsyncMock, patch

sys.modules['decky'] = types.SimpleNamespace(logger=logging.getLogger('test'))
spec = importlib.util.spec_from_file_location('apex_plugin', Path(__file__).resolve().parents[1] / 'main.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


def fake_supplies(root, power_now='0', ac_online='1'):
    """Write a minimal /sys/class/power_supply tree; None omits the attribute."""
    battery, adapter = Path(root, 'BATT'), Path(root, 'ACAD')
    battery.mkdir()
    adapter.mkdir()
    (battery / 'type').write_text('Battery\n')
    (battery / 'capacity').write_text('92\n')
    if power_now is not None:
        (battery / 'power_now').write_text(power_now + '\n')
    (adapter / 'type').write_text('Mains\n')
    (adapter / 'online').write_text(ac_online + '\n')
    return patch.object(module.Plugin, 'POWER_SUPPLY_DIR', Path(root))


class ChargeBackendTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        # Keep tests independent of the machine's real battery.
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        supplies = fake_supplies(tmp.name)
        supplies.start()
        self.addCleanup(supplies.stop)

    async def test_block_reporting_charging_at_zero_watts_is_idle(self):
        p = module.Plugin()
        p._charge_helper = AsyncMock(return_value='inhibit-charge|38|100|Charging')
        state = await p.get_charge_state()
        self.assertEqual((state['power_w'], state['ac_online']), (0.0, True))
        self.assertFalse(state['charging'])
        self.assertFalse(state['discharging'])

    async def test_measured_power_marks_real_charging(self):
        with tempfile.TemporaryDirectory() as root, fake_supplies(root, power_now='42082000'):
            p = module.Plugin()
            p._charge_helper = AsyncMock(return_value='inhibit-charge|38|100|Charging')
            state = await p.get_charge_state()
        self.assertEqual(state['power_w'], 42.1)
        self.assertTrue(state['charging'])

    async def test_discharging_on_ac_is_reported(self):
        with tempfile.TemporaryDirectory() as root, fake_supplies(root, power_now='-15000000'):
            p = module.Plugin()
            p._charge_helper = AsyncMock(return_value='inhibit-charge|80|100|Discharging')
            state = await p.get_charge_state()
        self.assertEqual(state['power_w'], 15.0)
        self.assertTrue(state['discharging'])
        self.assertTrue(state['ac_online'])

    async def test_missing_power_falls_back_to_status(self):
        with tempfile.TemporaryDirectory() as root, fake_supplies(root, power_now=None):
            p = module.Plugin()
            p._charge_helper = AsyncMock(return_value='inhibit-charge|38|100|Charging')
            state = await p.get_charge_state()
        self.assertIsNone(state['power_w'])
        self.assertTrue(state['charging'])

    async def test_state_read_from_actual_helper(self):
        p = module.Plugin()
        p._charge_helper = AsyncMock(return_value='inhibit-charge|92|100|Not charging')
        state = await p.get_charge_state()
        self.assertTrue(state['blocked'])
        self.assertEqual(state['battery_status'], 'Not charging')

    async def test_block_requires_confirmation(self):
        p = module.Plugin()
        p._charge_helper = AsyncMock(side_effect=['inhibit-charge', 'auto|92|100|Charging'])
        result = await p.set_charge_blocked(True)
        self.assertFalse(result['ok'])
        self.assertIsNone(result['blocked'])

    async def test_non_boolean_rejected_without_io(self):
        p = module.Plugin()
        p._charge_helper = AsyncMock()
        self.assertFalse((await p.set_charge_blocked('false'))['ok'])
        p._charge_helper.assert_not_awaited()

    async def test_missing_battery_and_bad_output_are_unavailable(self):
        for output in [RuntimeError('Battery missing'), 'bad|92|100|Charging']:
            p = module.Plugin()
            p._charge_helper = AsyncMock(side_effect=output) if isinstance(output, Exception) else AsyncMock(return_value=output)
            state = await p.get_charge_state()
            self.assertFalse(state['available'])
            self.assertIsNone(state['blocked'])

    async def test_set_serializes_with_poll_and_reads_back(self):
        p = module.Plugin()
        started, release = asyncio.Event(), asyncio.Event()
        calls = []
        async def helper(command):
            calls.append(command)
            if command == 'block':
                started.set()
                await release.wait()
                return 'inhibit-charge'
            return 'inhibit-charge|92|100|Charging'
        p._charge_helper = helper
        setter = asyncio.create_task(p.set_charge_blocked(True))
        await started.wait()
        poll = asyncio.create_task(p.get_charge_state())
        await asyncio.sleep(0)
        self.assertEqual(calls, ['block'])
        release.set()
        result, state = await asyncio.gather(setter, poll)
        self.assertTrue(result['ok'])
        self.assertTrue(state['blocked'])
        self.assertEqual(calls, ['block', 'status', 'status'])


if __name__ == '__main__':
    unittest.main()
