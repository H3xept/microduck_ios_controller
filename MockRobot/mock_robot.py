# /// script
# requires-python = ">=3.12"
# dependencies = [
#   "aiohttp>=3.11,<4",
#   "aiortc>=1.18,<2",
#   "numpy>=2",
#   "pillow>=11",
# ]
# ///
"""Local stand-in for the kissqyduck phone console (zero_web.py, port 8091).

Refusal texts are copied from the console and firmware sources so a client's
translation layer sees exactly what the robot would send.
"""
import argparse
import asyncio
import base64
import hashlib
import hmac
import io
import ipaddress
import json
import logging
import math
import random
import re
import secrets
import time
import uuid
from collections import OrderedDict, deque
from contextlib import suppress
from datetime import datetime
from fractions import Fraction
from http.cookies import CookieError, SimpleCookie
from urllib.parse import urlsplit

import av
import numpy as np
from aiohttp import WSMsgType, web
from aiortc import (MediaStreamTrack, RTCBundlePolicy, RTCConfiguration, RTCPeerConnection,
                    RTCRtpSender, RTCSessionDescription)
from aiortc.sdp import candidate_from_sdp
from PIL import Image, ImageDraw, ImageFont

VERSION = '1.0.377'
BUILD = '65d6914-feetech-ft6-control.141'
HOSTNAME = 'microduck-mock'
COOKIE = 'microduck_session'
COOKIE_AGE = 90 * 86400
MAX_BODY = 64 * 1024
OFFLINE = 'robotd /run/robotd.sock · [Errno 111] Connection refused'


class ApiError(Exception):
    def __init__(self, message, status=409):
        super().__init__(message)
        self.status = status


class Refused(ApiError):
    """robotd refused the action. The input helper then drops the pad's lease."""


# ---------------------------------------------------------------- catalog

MODELS = '/opt/robot/feetech-ft5-r5/'
WALK_MODEL = {
    'walk': MODELS + 'models/1cbf8730eadd75a5704332c9f3c10f60/policy.onnx',
    'roller': MODELS + 'roller/swizzle/policy.onnx',
}


def _skill(name, path, duration, **extra):
    return {'name': name, 'path': MODELS + path + '/policy.onnx', 'duration': duration,
            'command': [0.0, 0.0, 0.0], 'unwind': [0.0, 0.0, 0.0], 'unwind_s': 0.0,
            'chain': False, 'action_scale': 1.0, **extra}


SKILLS = [
    _skill('roulade', 'models/59e15d7b04d0c40e9b11b8a70bdecae6', 3.0, chain=True, gain_ratio=1.0, overridden=True),
    _skill('kick_right', 'models/67ad09d82f4865d222a7ae06f250cf9f', 0.5),
    _skill('kick_left', 'models/ee0376c927044cdece056ba1d3e6eac7', 0.5),
    _skill('roller_stand', 'roller/standup', 5.0),
    _skill('play_dead', 'models/9203bb8f5df15cffaa29f5315a722835', 5.0, gain_ratio=1.0),
]
BUILT_IN = ['ground_pick', 'sit_toggle']
RETIRED = {'flamingo', 'basketball', 'seated_scoot'}
DURATION = {**{row['name']: row['duration'] for row in SKILLS}, 'ground_pick': 4.0, 'sit_toggle': 2.0}
EXPRESSIONS = [
    {'name': name, 'label': label, 'meaning': meaning, 'skill': 'emotion_' + name, 'silent': False,
     'silent_skill': 'emotion_silent_' + name, 'sound_tag': name, 'seconds': seconds,
     'requires': 'manual_home_and_hold_walk_idle', 'stays_seated': name == 'devastated'}
    for name, label, meaning, seconds in (
        ('sad', '难过', '失落、伤心，低头表达难过', 7.5),
        ('devastated', '伤心欲绝', '非常难过；会坐下，结束后仍坐着', 8.5),
        ('curious', '好奇', '发现新东西，歪头好奇地观察', 3.0),
        ('mmh', '思考', '疑惑、思索、犹豫', 2.0),
        ('yes', '点头', '肯定、同意，正常点头', 1.5),
        ('yes_fast', '快速点头', '积极认同、连连点头', 1.5),
        ('no', '摇头', '否认、拒绝、不同意', 1.8),
        ('angry', '生气', '不满、恼怒', 2.6),
        ('excited', '兴奋', '发现喜欢的东西，惊喜、兴奋', 3.4),
        ('laugh', '大笑', '觉得有趣、开心大笑', 3.0),
        ('mock', '调皮', '开玩笑、调皮地打趣', 2.6),
        ('defiant', '不服气', '倔强、傲娇、不服气', 2.2),
        ('impatient', '不耐烦', '着急、等待得不耐烦', 2.6),
    )]
EXPRESSION_BY_NAME = {row['name']: row for row in EXPRESSIONS}
HEAD_AXES = {
    'neck_pitch': (-1.5707963267948966, 1.0471975511965976),
    'head_pitch': (-1.5707963267948966, 1.5707963267948966),
    'head_yaw': (-2.967059728390364, 2.967059728390357),
    'head_roll': (-0.4363323129986037, 0.43633231299856107),
}
CATALOG = {
    'play_dead_local': True, 'skills': SKILLS, 'built_in': BUILT_IN, 'expressions': EXPRESSIONS,
    'head_limits': {
        'source': 'kinematics::Model::alpha MJCF', 'kind': 'model_reference', 'unit': 'rad',
        'axes': {name: {'min': low, 'max': high} for name, (low, high) in HEAD_AXES.items()},
        'note': '指令目标范围，不代表实机已到位；仍经过现有模型、标定与舵机保护。',
        'directions': {'head_pitch': '负数抬头，正数低头', 'head_yaw': '正数向鸭子自身左侧，负数向右侧'}}}
PAD_BINDINGS = {'a': 'ground_pick', 'x': 'roulade', 'rb': 'kick_right', 'dpad_down': 'sit_toggle'}


# ---------------------------------------------------------------- robot body

class Robot:
    """What robotd and the hardware would report. Advanced by tick()."""

    def __init__(self):
        self.x = self.y = self.yaw = 0.0
        self.imu_started = self.last_tick = time.monotonic()
        self.volume = 50
        self.audio = {'id': 0, 'status': 'idle', 'message': '声音通道等待连接'}
        self.pickup = {'enabled': True, 'pause': 0.95, 'resume': 0.35}
        self.light = {'on': False, 'color': 'white', 'brightness': 60}
        self.light_restarting = False
        self.camera_sessions = 0
        self.ai_busy = False
        self.receipt = None
        self.receipt_at = self.off_at = self.on_at = math.inf
        self.boot()

    def boot(self):
        self.online = True
        self.boot_at = time.monotonic()
        self.homed = self.policy_enabled = self.sitting = False
        self.homing_until = None
        self.drive_mode = 'walk'
        self.behavior, self.behavior_at = 'none', 0.0
        self.busy, self.busy_until = None, 0.0
        self.twist, self.twist_at = (0.0, 0.0, 0.0), 0.0
        self.moving = (0.0, 0.0, 0.0)
        self.head = dict.fromkeys(HEAD_AXES, 0.0)
        self.request_id = 0

    def tick(self):
        now = time.monotonic()
        dt, self.last_tick = min(now - self.last_tick, 0.2), now
        if now >= self.on_at:
            self.off_at = self.on_at = math.inf
            self.boot()
        elif now >= self.off_at:
            self.online = False
            self.homed = self.policy_enabled = False
            self.behavior = 'none'
        if self.homing_until is not None and now >= self.homing_until:
            self.homing_until, self.homed = None, True
        if self.busy and now >= self.busy_until:
            if self.busy.endswith('devastated'):
                self.sitting = True
            self.busy = None
        self.moving = self._wanted(now) if self.walking and not self.busy and not self.sitting else (0.0, 0.0, 0.0)
        vx, vy, vyaw = self.moving
        self.x += (vx * math.cos(self.yaw) - vy * math.sin(self.yaw)) * dt
        self.y += (vx * math.sin(self.yaw) + vy * math.cos(self.yaw)) * dt
        self.yaw = math.remainder(self.yaw + vyaw * dt, math.tau)

    @property
    def walking(self):
        return self.online and self.homed and self.policy_enabled

    def _wanted(self, now):
        # robotd zeroes a velocity intent older than its 500 ms deadman.
        if any(self.twist) and now - self.twist_at <= 0.5:
            return self.twist
        t = now - self.behavior_at
        if self.behavior == 'explore':
            return 0.12, 0.0, 0.5 * math.sin(t / 3)
        if self.behavior in ('laser', 'person'):
            forward, left = self._target(t)
            return min(0.2, max(0.0, forward - 0.4)), 0.0, max(-1.0, min(1.0, 1.5 * math.atan2(left, forward)))
        return 0.0, 0.0, 0.0

    @staticmethod
    def _target(t):
        return 0.9 + 0.4 * math.sin(t / 4), 0.35 * math.sin(t / 2.5)

    def move(self, vx, vy, vyaw):
        self.twist, self.twist_at = (vx, vy, vyaw), time.monotonic()

    def start_button(self):
        if self.homed:
            self.policy_enabled = not self.policy_enabled
            if not self.policy_enabled:
                self.behavior, self.busy = 'none', None
        else:
            self.homing_until = time.monotonic() + 1.5

    def relax(self):
        # The firmware keeps phase "control" here, so Start can bring the robot back up.
        self.homed = self.policy_enabled = self.sitting = False
        self.homing_until = self.busy = None
        self.behavior = 'none'

    def do(self, skill):
        now = time.monotonic()
        expression = re.fullmatch(r'emotion_(?:silent_)?(\w+)', skill)
        if not self.online:
            raise ApiError('[Errno 111] Connection refused', 503)
        if expression:
            name = expression[1]
            if not (self.policy_enabled and self.homed):
                raise Refused('请由主人按 Start 先 HOME、再进入保持；AI 不自动上力')
            if self.drive_mode != 'walk':
                raise Refused('表情需要行走／保持模式')
            if self.busy or any(self.moving) or self.behavior != 'none':
                raise Refused('表情播放中、其他动作未结束、非静止或反馈未就绪；本次拒绝，不排队')
            seconds = EXPRESSION_BY_NAME[name]['seconds']
        else:
            if not self.policy_enabled:
                raise Refused('the policy is not driving — press Start on the pad')
            if not self.homed:
                raise Refused('the robot is still going to its home pose; try again in a moment')
            if skill != 'sit_toggle' and self.sitting:
                raise Refused('the robot is sitting — stand it up first')
            if skill != 'sit_toggle' and self.busy == 'rise':
                raise Refused('the robot is standing up')
            if skill == 'play_dead' and (self.drive_mode != 'walk' or self.busy or any(self.moving)):
                raise Refused('装死需行走模式、站立静止且无其他动作；就绪后重新短按 ←')
            seconds = DURATION[skill]
        if skill == 'sit_toggle':
            skill, self.sitting = ('rise' if self.sitting else 'sit'), not self.sitting
        self.busy, self.busy_until = skill, now + seconds
        self.request_id += 1

    def cancel(self, skill):
        if self.busy == skill:
            self.busy = None

    def shutdown(self):
        now = time.monotonic()
        if self.receipt and now - self.receipt_at < 20:
            return self.receipt
        self.receipt = {'accepted': True, 'shutdown_requested': True, 'shutdown_path': 'robot.shutdown',
                        'message': '官方关机请求已接收'}
        self.receipt_at, self.off_at, self.on_at = now, now + 2, now + 20
        self.relax()
        return self.receipt

    def ai_blockers(self):
        return [reason for ok, reason in (
            (self.homed, '尚未 HOME'), (self.policy_enabled, '策略未启用'),
            (self.behavior not in ('explore', 'laser'), '请先停止自由探索或激光追踪'),
            (self.behavior != 'person', '请先停止人物追踪')) if not ok]

    def behavior_motion(self):
        now = time.monotonic()
        report = {'mode': 'motion', 'phase': 'control', 'homed': self.homed, 'policy_enabled': self.policy_enabled,
                  'walk_model': WALK_MODEL[self.drive_mode], 'active': self.behavior}
        if self.behavior not in ('laser', 'person'):
            return report
        t = now - self.behavior_at
        lost = max(0.0, t % 15 - 12)  # out of sight for the last 3 s of every 15 s
        target = [round(value, 3) for value in self._target(t)]
        sample = {'camera': 'looking at 8 Hz', 'target_m': target, 'age_ms': int(lost * 1000) or int(t * 1000) % 125,
                  'head': True, 'twist': [round(value, 3) for value in self.moving]}
        if any(self.moving):
            sample['walk'] = True
        if self.behavior == 'laser':
            ray = [round(-target[1] / target[0], 3), 0.35]
            sample['dot'] = ({'seen': False, 'frame': [640, 480], 'pixels': 0} if lost else
                             {'seen': True, 'ray': ray, 'px': [round(320 + 400 * ray[0], 1), 380.0],
                              'frame': [640, 480], 'pixels': 14})
            report['laser'] = sample
        else:
            sample.update(target='person', stop_m=0.6, seen={'duck': 0, 'person': 0 if lost else 1})
            report['follow'] = sample
        return report

    def head_imu(self):
        now = time.monotonic()
        t = now - self.imu_started
        yaw = (0.1 * t + self.yaw + self.head['head_yaw']) / 2
        pitch = self.head['neck_pitch'] + self.head['head_pitch'] + 0.05 * math.sin(t / 5)
        roll = self.head['head_roll'] + 0.03 * math.sin(t / 7)
        cy, sy = math.cos(yaw), math.sin(yaw)
        cp, sp = math.cos(pitch / 2), math.sin(pitch / 2)
        cr, sr = math.cos(roll / 2), math.sin(roll / 2)
        quat = [cr * cp * cy + sr * sp * sy, sr * cp * cy - cr * sp * sy,
                cr * sp * cy + sr * cp * sy, cr * cp * sy - sr * sp * cy]
        accel = [-9.81 * math.sin(pitch), 9.81 * math.cos(pitch) * math.sin(roll),
                 9.81 * math.cos(pitch) * math.cos(roll)]
        return {'status': 'live', 'sensor': 'LSM6DSV16X', 'unavailable': None, 'hz': 60, 'axes': 'head',
                'frame': {'seq': int(t * 60), 'at_us': int(t * 1e6), 't_ns': time.monotonic_ns(),
                          'gyro': [0.0, 0.0, round(0.1 + self.moving[2], 4)],
                          'accel': [round(value, 4) for value in accel],
                          'quat': [round(value, 6) for value in quat],
                          'temp_c': round(36.5 + 0.5 * math.sin(t / 60), 2)}}


# ---------------------------------------------------------------- manual input

class Pad:
    """One input owner at a time, with the console helper's 0.6 s lease."""
    LEASE = 0.6
    HOLD_MS = 5200
    AXES = {'lx', 'ly', 'rx', 'ry', 'lt', 'rt', 'dx', 'dy'}
    BUTTONS = {'start', 'select', 'a', 'b', 'x', 'y', 'rb'}

    def __init__(self, robot):
        self.robot = robot
        self.owner = self.deadline = None
        self._reset()
        self.publish()

    def _reset(self):
        self.mode, self.previous = 'drive', set()
        self.left_since, self.still_until, self.pulse = None, 0.0, False
        self.select_at, self.shutdown_sent = None, False

    @property
    def active(self):
        return self.owner is not None and (self.deadline is not None or self.pulse)

    def status(self, reason=None):
        return {'accepted': True, 'available': True, 'real_connected': False, 'real_devices': [],
                'owner': self.owner, 'input_active': self.active, 'input_mode': self.mode,
                'interface': 'official robotd IPC', 'event_authoritative': True,
                'drive_speed': {'supported': False, 'speed': 0.3}, **({'reason': reason} if reason else {})}

    def publish(self, reason=None):
        self.cached = self.status(reason)
        return dict(self.cached)

    def release(self):
        if self.owner:
            self.robot.move(0, 0, 0)
        self.owner = self.deadline = None
        self._reset()

    def tick(self):
        now = time.monotonic()
        if self.deadline is not None and now >= self.deadline:
            if self.pulse:
                self.deadline = None
            else:
                self.release()
                self.publish('输入租期已结束；旧动作已清除')
        if self.pulse and now >= self.still_until:
            self.pulse = False
            if self.deadline is None:
                self.owner = None
            self.publish()

    def _frame(self, data):
        if not isinstance(data, dict) or set(data) != {'axes', 'buttons'}:
            raise ApiError('手柄帧字段无效')
        axes, buttons = data['axes'], data['buttons']
        if not isinstance(axes, dict) or set(axes) != self.AXES:
            raise ApiError('摇杆字段无效')
        for key, value in axes.items():
            low = 0 if key in ('lt', 'rt') else -1
            if type(value) not in (int, float) or not math.isfinite(value) or not low <= value <= 1:
                raise ApiError('摇杆值无效')
            if key in ('dx', 'dy') and value not in (-1, 0, 1):
                raise ApiError('方向键值无效')
        if (not isinstance(buttons, list) or not all(isinstance(name, str) for name in buttons)
                or len(buttons) != len(set(buttons)) or not set(buttons) <= self.BUTTONS):
            raise ApiError('按键字段无效')
        return axes, set(buttons) - {'b'}

    def state(self, owner, data):
        try:
            axes, buttons = self._frame(data)
        except ApiError as exc:
            self.release()
            self.publish(str(exc))
            raise
        if self.owner not in (None, owner):
            self.publish('另一网页正在控制；等待其释放输入')
            raise ApiError('另一网页正在控制；等待其释放输入')
        now = time.monotonic()
        self.owner = owner
        active = bool(buttons) or any(axes.values())
        if buttons or any(value for key, value in axes.items() if key not in ('lt', 'rt')):
            if self.pulse:
                self.robot.cancel('play_dead')
            self.still_until, self.pulse = 0.0, False
        held = not self.pulse and now < self.still_until
        self.deadline = now + self.LEASE if active or held else None
        try:
            if self._left_tap(axes, buttons, active, now):
                self.previous = set()
                self.robot.do('play_dead')
                self.deadline, self.still_until = now + self.LEASE, now + self.HOLD_MS / 1000
                return {**self.publish(), 'play_dead_hold_ms': self.HOLD_MS}
            self._buttons(axes, buttons, now)
        except Refused as exc:
            self.release()
            self.publish(str(exc))
            raise
        self._sticks(axes)
        self.previous = buttons | ({'dpad_down'} if axes['dy'] == 1 else set())
        if not self.active:
            # A neutral frame frees the owner but keeps the drive/head choice.
            self.owner, self.previous, self.select_at, self.shutdown_sent = None, set(), None, False
        return self.publish()

    def _left_tap(self, axes, buttons, active, now):
        only_left = axes['dx'] == -1 and not buttons and not any(v for k, v in axes.items() if k != 'dx')
        if only_left:
            self.left_since = now if self.left_since is None else self.left_since
            return False
        since, self.left_since = self.left_since, None
        return since is not None and not active and now - since < 0.5

    def _buttons(self, axes, buttons, now):
        down = buttons - self.previous
        if 'start' in down:
            self.robot.start_button()
        if 'y' in down:
            self.mode = 'drive' if self.mode == 'head' else 'head'
        if 'select' in down:
            self.select_at, self.shutdown_sent = now, False
        if 'select' in buttons and self.select_at is not None and not self.shutdown_sent and now - self.select_at >= 2:
            self.robot.shutdown()
            self.shutdown_sent = True
        if 'select' in self.previous and 'select' not in buttons:
            if self.select_at is not None and not self.shutdown_sent:
                self.robot.relax()
            self.select_at = None
        pressed = down & {'a', 'x', 'rb'}
        if axes['dy'] == 1 and 'dpad_down' not in self.previous:
            pressed = pressed | {'dpad_down'}
        for button in sorted(pressed):
            self.robot.do(PAD_BINDINGS[button])

    def _sticks(self, axes):
        lx, ly, rx, ry = (0 if abs(axes[key]) < 0.1 else axes[key] for key in ('lx', 'ly', 'rx', 'ry'))
        if self.mode == 'head':
            self.robot.move(0, 0, 0)
            wanted = {'neck_pitch': -ry * 2.5, 'head_pitch': ly * 2.5, 'head_yaw': -lx * 2.5, 'head_roll': rx * 2.5}
            self.robot.head = {name: min(HEAD_AXES[name][1], max(HEAD_AXES[name][0], value))
                               for name, value in wanted.items()}
        elif self.robot.drive_mode == 'roller':
            self.robot.move(-ly * (0.6 if ly <= 0 else 0.5), 0, -rx * 0.3)
        else:
            self.robot.move(-ly * 0.3, -lx * 0.3, -rx * 1.5)

    def close(self, owner):
        if owner == self.owner:
            self.release()
        return self.publish()

    def require_idle(self, owner):
        if self.owner not in (None, owner) or self.active:
            self.publish('手柄正在控制，请先松开输入')
            raise ApiError('手柄正在控制，请先松开输入')

    def skill(self, owner, name):
        self.require_idle(owner)
        available = {row['name'] for row in SKILLS}.union(BUILT_IN)
        available.update(row[key] for row in EXPRESSIONS for key in ('skill', 'silent_skill'))
        if name == 'roller_stand':
            raise ApiError('当前是步行模式，请先切到滑轮' if self.robot.drive_mode == 'walk' else
                           '请先启用滑轮运动，HOME、卸力或其他动作运行中无法起身' if not self.robot.walking else
                           'IMU 尚未确认倒地，直立时无需起身')
        if name not in available:
            raise ApiError('当前固件未提供此动作')
        try:
            self.robot.do(name)
        except Refused as exc:
            self.release()
            self.publish(str(exc))
            raise
        if name != 'play_dead':
            return self.publish()
        self.owner, self.deadline, self.pulse = owner, None, True
        self.still_until = time.monotonic() + self.HOLD_MS / 1000
        return {**self.publish(), 'play_dead_hold_ms': self.HOLD_MS, 'play_dead_local': True}


# ---------------------------------------------------------------- /api/mobile

LIGHT_COLORS = ('red', 'green', 'yellow', 'blue', 'magenta', 'cyan', 'white')
AUDIO_SOURCE = '官方 robotd 原生声音通道 · 种子 mock'


class Console:
    SEQ_TTL = 300

    def __init__(self):
        self.robot = Robot()
        self.pad = Pad(self.robot)
        self.sequences = {}
        self.switching_drive = False
        self.behavior_lock = asyncio.Lock()

    def tick(self):
        self.robot.tick()
        self.pad.tick()

    def status(self, ip):
        robot, now = self.robot, time.monotonic()
        t, online = now - robot.boot_at, robot.online
        on = lambda value: value if online else None
        return {
            'online': online,
            'behavior_motion': robot.behavior_motion() if online else dict.fromkeys(
                ('mode', 'phase', 'homed', 'policy_enabled', 'walk_model', 'active')),
            'firmware': on(BUILD), 'mode': on('motion'), 'phase': on('control'), 'timestamp': time.time(),
            'hostname': HOSTNAME, 'ips': [ip],
            'discovery': {'ip': ip, 'url': f'http://{ip}:8091/', 'ip_error': None},
            'cpu_temp_c': round(51 + 4 * math.sin(now / 40) + random.random(), 1),
            'cpu_percent': round(28 + 8 * math.sin(now / 13), 1), 'uptime_s': round(t, 1),
            'battery_v': on(round(7.9 + 0.3 * math.sin(now / 90), 2)),
            'hottest_servo_c': on(round(38 + 5 * math.sin(now / 70))),
            'servo_online': on(15), 'servo_sample_fresh': online, 'servo_sample_age_ms': on(random.randint(5, 40)),
            'servo_total': 15 if online else 0, 'imu_ready': on(True),
            'head_imu': robot.head_imu() if online else {'status': 'waiting', 'frame': None},
            'physical_gamepad': False, 'input_mode': self.pad.mode, 'controlled': self.pad.active,
            'message': '已连接' if online else OFFLINE,
            'mock_pose': {'x': round(robot.x, 3), 'y': round(robot.y, 3), 'yaw': round(robot.yaw, 3)}}

    def accept_seq(self, owner, lane, seq):
        now = time.monotonic()
        for key, (_, at) in list(self.sequences.items()):
            if now - at >= self.SEQ_TTL:
                del self.sequences[key]
        if seq <= self.sequences.get((owner, lane), (-1, 0))[0]:
            raise ValueError('已丢弃重复或过期指令')
        self.sequences[owner, lane] = seq, now

    @staticmethod
    def valid_seq(seq):
        return type(seq) is int and 0 <= seq <= 2 ** 53

    def catalog(self):
        if not self.robot.online:
            raise ApiError('[Errno 111] Connection refused', 503)
        return CATALOG

    async def control(self, owner, data):
        action = data.get('action')
        if action == 'get_volume':
            self.robot.audio = {'id': 0, 'status': 'idle', 'volume': self.robot.volume, 'volume_saved': None,
                                'initializing': False, 'source': AUDIO_SOURCE, 'message': AUDIO_SOURCE}
            return {'accepted': True, 'audio': self.robot.audio}
        if action == 'skills':
            return self.catalog()
        if action == 'get_drive_mode':
            if not self.robot.online:
                raise ApiError('[Errno 111] Connection refused', 503)
            return {'accepted': True, 'drive_mode': self.robot.drive_mode}
        if action == 'set_drive_mode':
            return await self._set_drive_mode(owner, data)
        if action == 'skill':
            name, seq = data.get('skill'), data.get('seq')
            if not isinstance(name, str) or not re.fullmatch('[a-z][a-z0-9_]{1,63}', name):
                raise ApiError('动作名称无效', 400)
            if name in RETIRED or not self.valid_seq(seq):
                raise ApiError('动作或序号无效', 400)
            self._manual_command(owner, seq)
            return self.pad.skill(owner, name)
        return self._pad_action(owner, data)

    def _pad_action(self, owner, data):
        started = time.monotonic()
        action, seq = data.get('action'), data.get('seq')
        if action == 'webpad_state':
            if not self.robot.online:
                raise ApiError(OFFLINE, 503)
            if self.robot.ai_busy:
                raise ApiError('AI 动作执行中，网页手柄输入已暂停；本次输入未排队')
        if set(data) - {'action', 'seq', 'frame', 'volume'}:
            raise ApiError('无效手柄请求', 400)
        if not self.valid_seq(seq):
            raise ApiError('无效请求序号', 400)
        if action not in ('connect', 'webpad_state', 'webpad_status', 'webpad_close', 'set_volume'):
            raise ApiError('此中控只使用官方手柄动作接口', 400)
        volume = data.get('volume')
        if action == 'set_volume' and (type(volume) is not int or not 0 <= volume <= 100):
            raise ApiError('音量必须为 0～100 的整数', 400)
        try:
            self.accept_seq(owner, 'input' if action in ('webpad_state', 'webpad_close') else action, seq)
        except ValueError as exc:
            raise ApiError(str(exc)) from None
        if action == 'set_volume':
            self.robot.volume = volume
            self.robot.audio = {'id': 0, 'status': 'idle', 'volume': volume, 'volume_saved': True,
                                'initializing': False, 'source': AUDIO_SOURCE,
                                'message': f'系统音量 {volume}% 已写入声卡并保存到 ALSA，Zero 开机由系统恢复'}
            return {'accepted': True, 'volume': volume, 'volume_saved': True, 'audio': self.robot.audio}
        if action in ('connect', 'webpad_status'):
            return {**self.pad.cached, 'audio': self.robot.audio}
        if action == 'webpad_close':
            result = dict(self.pad.cached) if self.robot.ai_busy else self.pad.close(owner)
        else:
            result = self.pad.state(owner, data.get('frame'))
        return {**result, 'audio': self.robot.audio,
                'control_rtt_ms': round((time.monotonic() - started) * 1000 + random.uniform(3, 9), 1)}

    def _manual_command(self, owner, seq):
        if self.robot.ai_busy:
            raise ApiError('控制输入正在使用，请稍后操作')
        self.accept_seq(owner, 'input', seq)

    async def _set_drive_mode(self, owner, data):
        target, seq = data.get('mode'), data.get('seq')
        if target not in ('walk', 'roller') or not self.valid_seq(seq):
            raise ApiError('运动方式或序号无效', 400)
        if self.switching_drive:
            raise ApiError('上一次运动方式切换尚未完成')
        self._manual_command(owner, seq)
        self.pad.require_idle(owner)
        if not self.robot.online:
            raise ApiError('[Errno 111] Connection refused', 503)
        if self.robot.drive_mode != target:
            self.switching_drive = True
            try:
                await asyncio.sleep(2)
                self.robot.drive_mode, self.robot.behavior = target, 'none'
            finally:
                self.switching_drive = False
        return {'accepted': True, 'drive_mode': target, 'confirmed': True}

    def release(self, owner, data):
        if 'seq' in data:
            return self._pad_action(owner, {'action': 'webpad_close', 'seq': data['seq']})
        if not self.robot.ai_busy:
            self.pad.close(owner)
        return {'accepted': True}

    # ---- behavior

    def behavior_status(self):
        robot = self.robot
        active = robot.behavior
        shared = '' if robot.drive_mode == 'walk' else '请先切换到步行模式。'
        explore = laser = person = shared
        if not laser and not robot.policy_enabled:
            laser = '请先启用步行并站稳。'
        if active == 'explore':
            laser = '请先停止自由探索。'
            person = person or '请先停止自由探索。'
        elif active == 'laser':
            explore = '请先停止激光追踪。'
            person = person or '请先停止激光追踪。'
        elif active == 'person':
            explore = laser = '请先停止人物追踪。'
        return {'accepted': True, 'active': active,
                'person': {'needs_model': False, 'installing': False, 'reason': person, 'blocked': False,
                           'available': not person},
                'explore': {'available': not explore, 'reason': explore},
                'laser': {'available': not laser, 'reason': laser}}

    async def behavior(self, data):
        action = data.get('action')
        if set(data) != {'action'} or action not in ('status', 'explore', 'laser', 'person', 'prepare_person', 'stop'):
            raise ApiError('无效的自主行为请求', 400)
        if not self.robot.online:
            raise ApiError('[Errno 111] Connection refused', 503)
        if action in ('status', 'prepare_person'):
            return self.behavior_status()
        if action != 'stop' and self.behavior_lock.locked():
            raise ApiError('另一条行为指令正在处理，请确认运行状态后再操作。', 503)
        async with self.behavior_lock:
            if action != 'stop':
                before = self.behavior_status()
                if before['active'] == action:
                    return before
                if before['active'] != 'none':
                    raise ApiError('请先停止当前自主行为，并确认运行状态。', 400)
                if not before[action]['available']:
                    raise ApiError(before[action]['reason'], 400)
                if self.robot.ai_busy:
                    raise ApiError('AI 动作正在执行，请等待本次动作结束。', 400)
            await asyncio.sleep(0.3)
            self.robot.behavior = 'none' if action == 'stop' else action
            self.robot.behavior_at = time.monotonic()
            return self.behavior_status()

    # ---- pickup

    def pickup(self, data):
        saved, message = self.robot.pickup, None
        if data == {'action': 'status'}:
            change = {}
        elif data.get('action') != 'set':
            raise ApiError('抱起检测请求无效', 400)
        elif set(data) == {'action', 'enabled'} and type(data['enabled']) is bool:
            change = {'enabled': data['enabled']}
        elif set(data) == {'action', 'pause_threshold'}:
            value = data['pause_threshold']
            if (type(value) not in (int, float) or not 0.80 <= value <= 0.99
                    or abs(value * 100 - round(value * 100)) > 1e-7):
                raise ApiError('触发阈值须在 0.80 至 0.99 之间，步长为 0.01', 400)
            change = {'pause': value}
            message = f'触发阈值 {value:.2f} 已保存在本机。' + ('运动循环已确认。' if saved['enabled'] else '')
        else:
            raise ApiError('每次只设置一个抱起检测选项', 400)
        if not self.robot.online:
            return {'available': False, 'accepted': False, 'enabled': None,
                    'message': '未连接到机器人服务，启动已有服务后即可查看或修改；已保存的设置仍会保留。'}
        saved.update(change)
        on = saved['enabled']
        return {'accepted': True, 'available': True, 'enabled': on, 'active': on, 'live': True, 'applied': True,
                'thresholds_supported': True, 'threshold_message': '',
                'pause_threshold': saved['pause'], 'resume_threshold': saved['resume'],
                'applied_pause_threshold': saved['pause'] if on else None,
                'applied_resume_threshold': saved['resume'] if on else None,
                'message': message or '抱起检测已' + ('开启' if on else '关闭') + '；已保存在本机，重新上电后沿用。'}

    # ---- face light

    async def face_light(self, data):
        robot = self.robot
        if data == {'action': 'restart'}:
            if robot.light_restarting:
                return {'accepted': False, 'restarted': False, 'message': '灯光正在操作，请稍候。'}
            robot.light_restarting = True
            try:
                await asyncio.sleep(2)
            finally:
                robot.light_restarting = False
            return {'accepted': True, 'restarted': True, 'message': '灯光已重启，请核对实灯。'}
        action, on = data.get('action'), data.get('on')
        if action == 'set' and on is True:
            if (set(data) != {'action', 'on', 'color', 'brightness'} or data['color'] not in LIGHT_COLORS
                    or type(data['brightness']) is not int or not 1 <= data['brightness'] <= 100):
                raise ApiError('请指定补光颜色和 1 至 100 的亮度', 400)
        elif not (action == 'set' and on is False and set(data) == {'action', 'on'}) and data != {'action': 'status'}:
            raise ApiError('补光指令无效', 400)
        if robot.light_restarting:
            return {'available': False, 'message': '正在重启灯光…'}
        if action == 'status':
            return self._lights()
        if not robot.online:
            raise ApiError('robotd 未运行，请先启动 ZERO 服务。', 503)
        robot.light.update({key: data[key] for key in ('on', 'color', 'brightness') if key in data})
        return {'accepted': True, 'available': True, 'm4_present': True}

    def _lights(self):
        light = self.robot.light
        on = light['on']
        color, brightness = (light['color'], light['brightness']) if on else (None, 0)
        off = {'state': 'off', 'color': None}
        return {'available': True, 'm4_present': True,
                'lights': {
                    'D1': {'state': 'steady', 'color': 'green'}, 'D2': off, 'D3': off,
                    'D4': {'state': 'steady', 'color': 'red'} if self.robot.camera_sessions else off,
                    'D5': {'state': 'blink', 'color': 'yellow'}, 'D6': {'state': 'steady', 'color': 'cyan'},
                    'D7': {'state': 'steady' if on else 'off', 'color': color, 'brightness': brightness}},
                'on': on, 'color': color, 'brightness': brightness}


# ---------------------------------------------------------------- camera picture

WIDTH, HEIGHT, FPS = 640, 480, 15
_BARS = np.repeat(np.array([[200, 200, 200], [200, 200, 0], [0, 200, 200], [0, 200, 0],
                            [200, 0, 200], [200, 0, 0], [0, 0, 200], [40, 40, 40]], np.uint8), WIDTH // 8, axis=0)
_BIG, _SMALL = ImageFont.load_default(44), ImageFont.load_default(26)


def test_picture(index):
    """Scrolling color bars, a bouncing dot, the wall clock and a frame counter."""
    row = np.roll(_BARS, index * 2, axis=0)
    image = Image.fromarray(np.ascontiguousarray(np.broadcast_to(row, (HEIGHT, WIDTH, 3))))
    draw = ImageDraw.Draw(image)
    draw.rectangle((90, 150, 550, 320), fill=(0, 0, 0))
    draw.text((320, 190), 'MOCK CAMERA', font=_BIG, fill=(255, 255, 255), anchor='mm')
    draw.text((320, 245), datetime.now().strftime('%H:%M:%S.%f')[:-4], font=_BIG, fill=(255, 220, 0), anchor='mm')
    draw.text((320, 295), f'frame {index}', font=_SMALL, fill=(180, 180, 180), anchor='mm')
    x = 30 + abs((index * 7) % (2 * (WIDTH - 60)) - (WIDTH - 60))
    y = 410 + round(30 * math.sin(index / 5))
    draw.ellipse((x - 24, y - 24, x + 24, y + 24), fill=(255, 120, 0), outline=(255, 255, 255), width=3)
    return image


class PatternTrack(MediaStreamTrack):
    kind = 'video'

    def __init__(self):
        super().__init__()
        self.started, self.index = None, 0

    async def recv(self):
        now = time.monotonic()
        if self.started is None:
            self.started = now
        else:
            # Skip slots after a stall instead of sending a burst.
            self.index = max(self.index + 1, int((now - self.started) * FPS))
            await asyncio.sleep(max(0.0, self.started + self.index / FPS - now))
        frame = av.VideoFrame.from_image(test_picture(self.index)).reformat(format='yuv420p')
        frame.pts, frame.time_base = self.index * (90000 // FPS), Fraction(1, 90000)
        return frame


# ---------------------------------------------------------------- camera signalling

def camera_codecs():
    """H.264 only, like mediad; constrained baseline first. VP8 when there is no H.264 encoder."""
    name = 'video/H264' if 'libx264' in av.codecs_available else 'video/VP8'
    codecs = [codec for codec in RTCRtpSender.getCapabilities('video').codecs if codec.mimeType == name]
    return sorted(codecs, key=lambda codec: codec.parameters.get('profile-level-id') != '42e01f')


class CameraPeer:
    """One browser or app on the signalling socket. The robot side always sends the offer."""
    PRODUCER = str(uuid.uuid4())

    def __init__(self, ws, robot):
        self.ws, self.robot = ws, robot
        self.sessions = {}

    async def send(self, **message):
        if not self.ws.closed:
            with suppress(ConnectionResetError):
                await self.ws.send_json(message)

    async def message(self, data):
        kind, ident = data.get('type'), data.get('sessionId')
        if kind == 'list':
            await self.send(type='list', producers=[{'id': self.PRODUCER, 'meta': {
                'name': HOSTNAME, 'serial': 'MOCK0001', 'simulated': 'true', 'release': '0.23.2', 'api_version': '71'}}])
        elif kind == 'startSession':
            if data.get('peerId') != self.PRODUCER:
                await self.send(type='error', details=f"No producer with ID: '{data.get('peerId')}'")
                return
            await self.start_session()
        elif kind == 'peer':
            if ident not in self.sessions:
                await self.send(type='error', details=f'Session {ident} doesn\'t exist')
            elif data.get('sdp'):
                await self.answer(ident, data['sdp'])
            elif data.get('ice'):
                await self.remote_ice(ident, data['ice'])
        elif kind == 'endSession':
            await self.end(ident)

    async def start_session(self):
        ident = str(uuid.uuid4())
        pc = RTCPeerConnection(RTCConfiguration(iceServers=[], bundlePolicy=RTCBundlePolicy.MAX_BUNDLE))
        self.sessions[ident] = pc, []
        self.robot.camera_sessions += 1
        await self.send(type='sessionStarted', peerId=self.PRODUCER, sessionId=ident)

        @pc.on('connectionstatechange')
        async def changed():
            logging.info('camera %s: %s', ident[:8], pc.connectionState)
            if pc.connectionState == 'failed' and ident in self.sessions:
                await self.end(ident)
                await self.send(type='endSession', sessionId=ident)

        pc.addTransceiver(PatternTrack(), direction='sendonly').setCodecPreferences(camera_codecs())
        pc.createDataChannel('control')
        await pc.setLocalDescription(await pc.createOffer())

        # aiortc gathers before it returns the offer. Move its candidates to trickle messages.
        lines, trickle, section = [], {}, -1
        for line in pc.localDescription.sdp.splitlines():
            if line.startswith('m='):
                section += 1
            if line.startswith('a=candidate:'):
                trickle.setdefault(line[2:], section)
            elif line != 'a=end-of-candidates':
                lines.append(line)
        await self.send(type='peer', sessionId=ident, sdp={'type': 'offer', 'sdp': '\r\n'.join(lines) + '\r\n'})
        for candidate, index in trickle.items():
            await self.send(type='peer', sessionId=ident, ice={'candidate': candidate, 'sdpMLineIndex': index})

    async def answer(self, ident, sdp):
        pc, pending = self.sessions[ident]
        await pc.setRemoteDescription(RTCSessionDescription(sdp['sdp'], sdp['type']))
        codec = re.search(r'a=rtpmap:\d+ (H264|VP8)/', sdp['sdp'])
        logging.info('camera %s: answer received, codec %s', ident[:8], codec[1] if codec else 'none')
        for ice in pending:
            await self.remote_ice(ident, ice)
        pending.clear()

    async def remote_ice(self, ident, ice):
        pc, pending = self.sessions[ident]
        if pc.remoteDescription is None:
            pending.append(ice)
            return
        text = (ice.get('candidate') or '').removeprefix('candidate:')
        if not text:
            return  # end-of-candidates marker; checks keep running without it
        candidate = candidate_from_sdp(text)
        candidate.sdpMLineIndex = ice.get('sdpMLineIndex')
        await pc.addIceCandidate(candidate)

    async def end(self, ident):
        session = self.sessions.pop(ident, None)
        if session:
            self.robot.camera_sessions -= 1
            await session[0].close()

    async def close(self):
        for ident in list(self.sessions):
            await self.end(ident)


# ---------------------------------------------------------------- AI

DEFAULT_VOICE = 'zh_female_vv_jupiter_bigtts'
VISION_BUSY = ('queued', 'waiting_motion', 'capturing', 'recognizing')
CAPTURE_FIELDS = ('capture_id', 'width', 'height', 'captured_at_ms', 'mean_luma', 'exposure_ready',
                  'exposure_warning', 'wait_seconds', 'sample_count', 'lift_applied', 'photo_gamma', 'image_warning',
                  'read_ms', 'image_ms', 'capture_ms', 'api_ms', 'total_ms', 'capture_backend', 'image_bytes')
PERSONA = (
    '【身份定位】你是 Microduck 实体小鸭机器人的语音与动作助手，代表这只小鸭和用户交流。'
    '你的职责是自然语音对话、理解用户意图，并通过当前会话提供的工具与小鸭的身体互动。\n'
    '【回复规则】默认使用中文口语，通常一句话；每次回复最多20字，含标点。'
    '直接回应当前问题，不反复自我介绍，不使用标题、Markdown、代码或长列表。')
TURNS = (
    ('你好呀，小鸭子', '你好！今天想和我玩什么？', None),
    ('你能听懂我说话吗', '当然能，我听得很清楚。', ('express_emotion', {'emotion': 'yes'})),
    ('今天天气怎么样', '我还看不到天气，你告诉我吧。', None),
    ('给你带了一个新玩具', '哇，快拿给我看看！', ('express_emotion', {'emotion': 'excited'})),
    ('看看我手里拿的是什么', '我看到彩色条纹和一个橙色圆点。', ('inspect_scene', {'question': '我手里的物品是什么？'})),
    ('那你会唱歌吗', '嘎嘎，这就是我的歌。', None),
)


class Conversation:
    """Port of ai_conversation.py: event rows become message upserts and a phase."""

    def __init__(self):
        self.messages = OrderedDict()
        self.sequence = self.session = self.revision = 0
        self.user_key = None
        self.phase, self.note = 'stopped', '尚未启动豆包对话'
        self.phase_at_ms = now_ms()

    def begin(self):
        self.session += 1
        self.user_key = None

    def put(self, key, role, event, **fields):
        key = (self.session, *key)
        if key not in self.messages:
            self.sequence += 1
            self.messages[key] = {'id': self.sequence, 'role': role, 'at': event['at']}
        self.messages[key].update(fields)
        while len(self.messages) > 200:
            self.messages.popitem(last=False)
        return dict(self.messages[key])

    def record(self, event):
        kind, final = event['kind'], event.get('final') is True
        message = phase = note = None
        if kind == 'provider_connecting':
            phase, note = 'connecting', '正在连接豆包…'
        elif kind == 'provider_session' and event['event'] == 'session.created':
            phase, note = 'listening', '豆包已连接，可以对着 HAT 说话'
        elif kind == 'transcript':
            self.user_key = 'user', event['item_id']
            message = self.put(self.user_key, 'user', event, text=event['text'], final=final, type='text')
            phase, note = (('waiting', '已识别，等待豆包回复…') if final else
                           ('transcribing', '正在识别，停顿 1.5 秒可自动断句'))
        elif kind == 'input_turn_commit':
            phase, note = 'committing', ('停顿 1.5 秒，已自动提交…' if event['reason'] == 'timeout' else
                                         '本句已提交，等待豆包确认并回复…')
        elif kind == 'input_turn_committed':
            phase, note = 'waiting', '豆包已确认本句输入，等待最终识别或回复…'
        elif kind == 'assistant_text':
            message = self.put(('assistant', event['message_id']), 'assistant', event, text=event['text'], final=final,
                               blocked=event['blocked'], audio_id=event['audio_id'], type='text')
            phase, note = ('ready', '豆包已返回文字') if final else ('replying', '豆包正在回复…')
        elif kind == 'tool_call':
            phase, note = (('vision', '豆包正在拍照识图…') if event['name'] == 'inspect_scene' else
                           ('acting', '豆包正在调用动作：' + event['name']))
        elif kind == 'vision_preview':
            if (self.session, 'vision', event['capture_id']) not in self.messages:
                return None
            message = self.put(('vision', event['capture_id']), 'system', event, image_available=True,
                               width=event['width'], height=event['height'])
        elif kind == 'vision_state':
            phase, note = 'vision', event['message']
            request, state = event.get('request_id'), event['phase']
            if state in ('waiting_motion', 'capturing'):
                known = self.messages.get((self.session, 'vision', request))
                parent = {} if event['source'] == 'button' or not self.user_key else self.messages.get(
                    (self.session, *self.user_key), {})
                message = self.put(('vision', request), 'system', event, type='vision', final=False,
                                   text='等待模型动作结束…' if state == 'waiting_motion' else '正在拍照识图…',
                                   question=event['question'], capture_id=request,
                                   parent_id=known['parent_id'] if known else parent.get('id'))
            elif state == 'error':
                phase = 'ready'
                key = ('vision', request) if request else ('vision_error', event['id'])
                message = self.put(key, 'system', event, type='vision', text=note, final=True)
        elif kind == 'vision_result':
            message = self.put(('vision', event['capture_id']), 'system', event, type='vision', final=True,
                               text=event['observation'], question=event['question'], capture_id=event['capture_id'],
                               distance=event.get('distance'))
            phase, note = 'ready', '识图结果已返回，语音提问可听回答'
        elif kind == 'tool_feedback':
            result = event['result']
            if event['name'] == 'inspect_scene':
                accepted = result.get('accepted')
                key = ('vision', result['capture_id']) if accepted else ('tool', event['call_id'])
                message = self.put(key, 'system', event, type='vision', name='inspect_scene', result=result, final=True,
                                   question=event['arguments'].get('question', ''), capture_id=result.get('capture_id'),
                                   distance=result.get('distance'),
                                   text=result['observation'] if accepted else '未识别：' + result['reason'])
                phase, note = 'waiting', '识图结果已回传，等待豆包语音回答…'
            else:
                message = self.put(('tool', event['call_id']), 'assistant', event, type='action', name=event['name'],
                                   arguments=event['arguments'], result=result, final=True)
                phase, note = 'ready', '豆包已返回动作结果'
        elif kind == 'model_turn_finished':
            phase, note = 'ready', '本轮已结束，可以继续说话'
        elif kind == 'provider_stop':
            phase, note = 'stopped', '会话已停止'
        elif kind == 'provider_error':
            phase, note = 'error', event['reason']
            message = self.put(('error', event['id']), 'system', event, type='text', text=note, final=True)
        if phase is None and message is None:
            return None
        if phase is not None:
            if phase != self.phase:
                self.phase_at_ms = now_ms()
            self.phase, self.note = phase, note
        self.revision = event['id']
        return {'revision': self.revision, 'phase': self.phase, 'note': self.note, 'phase_at_ms': self.phase_at_ms,
                'messages': [message] if message else [],
                'oldest_id': next(iter(self.messages.values()))['id'] if self.messages else 0}

    def snapshot(self):
        return {'revision': self.revision, 'phase': self.phase, 'note': self.note, 'phase_at_ms': self.phase_at_ms,
                'messages': [dict(message) for message in self.messages.values()]}


def now_ms():
    return round(time.time() * 1000)


def denied(message):
    return ApiError(message, 400)


def quack_pcm(seconds):
    """24 kHz mono PCM16: a warbling tone with syllable-like gaps."""
    t = np.arange(int(24000 * seconds)) / 24000
    pitch = 420 + 90 * np.sin(math.tau * 1.3 * t)
    envelope = np.clip(np.sin(math.tau * 2.5 * t) + 0.3, 0, 1) * np.minimum(1, np.minimum(t, seconds - t) * 50)
    return (np.sin(math.tau * np.cumsum(pitch) / 24000) * envelope * 9000).astype('<i2').tobytes()


class AI:
    def __init__(self, robot, pad, keys=True):
        self.robot, self.pad = robot, pad
        self.instance_id = uuid.uuid4().hex
        self.events, self.counter = deque(maxlen=3000), 0
        self.listeners = {}  # asyncio.Event -> bounded audio rows for that stream
        self.conversation = Conversation()
        self.lock = asyncio.Lock()
        self.worker, self.tasks = None, set()
        self.api_key = 'mock-speech-key' if keys else ''
        self.vision_key = 'mock-vision-key' if keys else ''
        self.vision_model, self.vision_enabled = 'doubao-seed-2-1-lite-260915', False
        self.persona, self.voice_id = PERSONA, DEFAULT_VOICE
        self.voices = [{'name': '当前音色', 'id': DEFAULT_VOICE},
                       {'name': '爽快思思', 'id': 'zh_female_shuangkuaisisi_moon_bigtts'}]
        self.voice_selection = {'phase': 'idle', 'message': '当前音色', 'request_id': ''}
        self.voice_revision, self.voice_state_revision = -1, 0
        self.configuration_saved = keys
        self.muted = False
        self.skills, self.expressions, self.catalog_error = [], [], ''
        self.camera_profile = {'phase': 'idle', 'message': '按需取景 · 拍照时临时唤醒'}
        self.camera_revision = 0
        self.vision = {'phase': 'idle', 'message': '尚未拍照', 'observation': '', 'error': ''}
        self.photos = OrderedDict()
        self.captures = 0
        self.speech_session = ''
        self.speech = {'phase': 'idle', 'request_id': '', 'enabled': False, 'message': '豆包说话未启用'}
        self._clear_session()
        self.log('ai_ready', console_version=VERSION, message='语音与独立动作就绪；摄像头默认按需取景。')

    def _clear_session(self):
        self.provider_ready = self.voice_unlocked = False
        self.speech_revision, self.error, self.mic_level = -1, '', None
        self.last_user_text = self.last_assistant_text = ''
        self.last_user_final, self.last_assistant_blocked = True, False
        self.block_reason, self.user_talking, self.pending = '', False, None

    @property
    def running(self):
        return self.worker is not None and not self.worker.done()

    # ---- events

    def log(self, kind, **fields):
        self.counter += 1
        event = {**fields, 'id': self.counter, 'at': datetime.now().isoformat(timespec='milliseconds'), 'kind': kind}
        if kind == 'mic_level':
            self.mic_level = {**fields, 'received_at_ms': now_ms()}
        elif kind == 'transcript':
            self.last_user_text, self.last_user_final = fields['text'], fields['final']
        elif kind == 'assistant_text':
            self.last_assistant_text, self.last_assistant_blocked = fields['text'], fields['blocked']
        elif kind == 'vision_state':
            if fields['phase'] in ('queued', 'waiting_motion', 'capturing'):
                for name in CAPTURE_FIELDS:
                    self.vision.pop(name, None)
            self.vision.update(fields)
        elif kind in ('camera_exposure', 'vision_image', 'vision_timing'):
            self.vision.update(fields)
        elif kind == 'camera_profile':
            self.camera_profile.update(fields)
        elif kind == 'provider_stop' and self.vision['phase'] in VISION_BUSY:
            self.vision.update(phase='stopped', message='识图已随会话停止', error='')
        update = self.conversation.record(event)
        if update:
            event['conversation_update'] = update
        self.events.append(event)
        for wake in self.listeners:
            wake.set()

    def relay_audio(self, audio_id, sequence, phase, **data):
        row = {'kind': 'assistant_audio_replay', 'audio_id': audio_id, 'sequence': sequence, 'phase': phase,
               'rate': 24000, **data}
        for wake, rows in self.listeners.items():
            rows.append(row)
            wake.set()

    async def stream(self, after):
        """Yield events newer than `after`, live audio rows, and None after 3 s of silence."""
        if after > self.counter:
            after = 0
        wake, audio = asyncio.Event(), deque(maxlen=24)
        self.listeners[wake] = audio
        try:
            while True:
                if self.events[-1]['id'] <= after and not audio:
                    wake.clear()
                    try:
                        await asyncio.wait_for(wake.wait(), 3)
                    except TimeoutError:
                        yield None
                        continue
                unseen = [event for event in self.events if event['id'] > after]
                live = list(audio)
                audio.clear()
                for event in unseen:
                    after = event['id']
                    yield event
                for row in live:
                    yield row
        finally:
            del self.listeners[wake]

    def shared(self, operation):
        self.log('shared_status', operation=operation, instance_id=self.instance_id,
                 speech_session=self.speech_session)

    def status(self):
        return {
            'running': self.running, 'provider_ready': self.provider_ready, 'provider': '豆包实时语音 3.0',
            'voice_unlocked': self.voice_unlocked, 'speech': dict(self.speech),
            'speech_revision': self.speech_revision, 'speech_session': self.speech_session, 'muted': self.muted,
            'skills': self.skills, 'expressions': self.expressions,
            'head_limits': {name: [max(low, -2.5), min(high, 2.5)] for name, (low, high) in HEAD_AXES.items()}
            if self.skills else {},
            'conversation': self.conversation.snapshot(), 'credentials_present': bool(self.api_key),
            'error': self.error, 'configuration_saved': self.configuration_saved, 'configuration_error': '',
            'trace_file': 'AI-Dialogue-ZERO.jsonl', 'connected': True, 'audio_route': 'Zero / HAT 麦克风与扬声器',
            'execution_host': 'Zero', 'mic_level': self.mic_level, 'last_user_text': self.last_user_text,
            'last_assistant_text': self.last_assistant_text, 'last_user_final': self.last_user_final,
            'last_assistant_blocked': self.last_assistant_blocked, 'voice_id': self.voice_id,
            'persona': self.persona, 'voices': self.voices, 'voice_selection': dict(self.voice_selection),
            'voice_revision': self.voice_revision, 'voice_state_revision': self.voice_state_revision,
            'camera_profile': dict(self.camera_profile), 'camera_revision': self.camera_revision,
            'vision': {**self.vision, 'enabled': self.vision_enabled, 'credentials_present': bool(self.vision_key),
                       'model': self.vision_model, 'backlight': False},
            'mode': 'real', 'test_build': True, 'instance_id': self.instance_id, 'event_cursor': self.counter,
            'catalog_error': self.catalog_error}

    # ---- POST commands

    async def command(self, action, data):
        name, method, takes_body = {
            'configure': ('configure', self.configure, True), 'voices': ('set_voices', self.set_voices, True),
            'voice': ('set_voice', self.set_voice, True), 'start': ('start', self.start, False),
            'stop': ('stop', self.stop, False), 'audio': ('set_audio', self.set_audio, True),
            'speech': ('set_speech', self.set_speech, True),
            'camera-mode': ('set_camera_mode', self.set_camera_mode, True),
            'commit': ('commit_input', self.commit_input, False),
            'vision': ('inspect_scene', self.inspect_scene, True), 'skills': ('load_skills', self.load_skills, False),
        }[action]
        async with self.lock:
            result = method(data) if takes_body else method()
            if asyncio.iscoroutine(result):
                await result
            reply = {'skills': self.skills} if action == 'skills' else self.status()
            self.shared(name)
            if action == 'stop' and self.worker is not None:
                # The worker reports its end only after stop() has answered.
                self.worker = None
                self.log('provider_stop', message='本次语音会话结束')
                self.shared('session_closed')
            return reply

    def spawn(self, coroutine):
        task = asyncio.create_task(coroutine)
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)

    @staticmethod
    def _voice_rows(rows, selected, strict):
        if not isinstance(rows, list) or not 1 <= len(rows) <= 32:
            raise denied('请保留 1～32 个音色')
        result, ids, names = [], set(), set()
        for row in rows:
            if not isinstance(row, dict) or set(row) != {'name', 'id'}:
                raise denied('音色需要名称和 ID')
            ident, name = row['id'], row['name']
            if not isinstance(ident, str) or not re.fullmatch('[A-Za-z0-9_-]{1,150}', ident):
                raise denied('音色编号无效')
            if not isinstance(name, str) or not 1 <= len(name.strip()) <= 40 or any(ord(c) < 32 for c in name):
                raise denied('音色名称需为 1～40 字')
            name = name.strip()
            if ident in ids or name.casefold() in names:
                raise denied('音色名称和 ID 不能重复')
            ids.add(ident)
            names.add(name.casefold())
            result.append({'name': name, 'id': ident})
        if selected not in ids:
            if strict:
                raise denied('请先切换到其他音色，再删除当前音色')
            if len(result) >= 32:
                raise denied('音色列表已满')
            result.append({'name': '当前音色' if selected[:40].casefold() in names else selected[:40], 'id': selected})
        return result

    def configure(self, data):
        if self.running:
            raise denied('请先停止 AI，再修改语音或视觉配置')
        if set(data) - {'api_key', 'voice_id', 'muted', 'persona', 'vision_api_key', 'vision_model', 'vision_enabled',
                        'vision_backlight', 'voices'}:
            raise denied('配置字段无效')
        muted, key = data.get('muted', self.muted), data.get('api_key', self.api_key)
        voice, persona = data.get('voice_id', self.voice_id), data.get('persona', self.persona)
        vision_key, model = data.get('vision_api_key', self.vision_key), data.get('vision_model', self.vision_model)
        enabled = data.get('vision_enabled', self.vision_enabled)
        if type(muted) is not bool:
            raise denied('静音状态无效')
        if not isinstance(key, str) or 'api_key' in data and not 10 <= len(key.strip()) <= 300:
            raise denied('豆包密钥无效')
        if not isinstance(voice, str) or not re.fullmatch('[A-Za-z0-9_-]{1,150}', voice):
            raise denied('音色编号无效')
        voices = self._voice_rows(data.get('voices', self.voices), voice, False)
        if not isinstance(persona, str) or not 1 <= len(persona.strip()) <= 4000:
            raise denied('角色规则文本需为1到4000字')
        if not isinstance(vision_key, str) or not re.fullmatch('|[!-~]{10,300}', vision_key.strip()):
            raise denied('视觉密钥无效')
        if not isinstance(model, str) or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]{0,149}', model):
            raise denied('视觉模型编号无效，请填写模型 ID 或 ep- 开头的接入点 ID')
        if type(enabled) is not bool:
            raise denied('摄像头常开开关无效')
        if type(data.get('vision_backlight', False)) is not bool:
            raise denied('逆光提亮开关无效')
        self.muted, self.api_key, self.voice_id, self.voices = muted, key.strip(), voice, voices
        self.persona, self.vision_key = persona.strip(), vision_key.strip()
        self.vision_model, self.vision_enabled = model, enabled
        self.voice_state_revision += 1
        self.configuration_saved = True
        self.log('configuration', message='语音、视觉和角色配置已保存到本机，启动 AI 时生效。')

    def set_voices(self, data):
        if set(data) != {'voices'}:
            raise denied('音色列表字段无效')
        if self.running and self.voice_selection['phase'] == 'pending':
            raise denied('请先等待音色切换确认，或重连 AI')
        self.voices = self._voice_rows(data['voices'], self.voice_id, True)
        self.voice_state_revision += 1

    def set_voice(self, data):
        if set(data) != {'voice_id'}:
            raise denied('音色切换字段无效')
        ident = data['voice_id']
        if ident not in [row['id'] for row in self.voices]:
            raise denied('请先添加这个音色 ID')
        if self.running:
            if not self.provider_ready:
                raise denied('豆包会话尚未就绪')
            if self.voice_selection['phase'] == 'pending':
                raise denied('上次音色切换尚未确认，请等待或重连 AI')
            request = uuid.uuid4().hex
            self._voice_event('pending', ident, request, '正在等待豆包确认音色')
            self.spawn(self._confirm_voice(ident, request))
        else:
            self.voice_id = ident
            self.voice_selection = {'phase': 'confirmed', 'voice_id': ident, 'message': '启动 AI 时使用所选音色'}
            self.voice_state_revision += 1

    def _voice_event(self, phase, ident, request, message):
        self.voice_revision += 1
        self.voice_state_revision += 1
        self.voice_selection = {'phase': phase, 'voice_id': ident, 'request_id': request, 'message': message}
        self.log('voice_selection', **self.voice_selection, voice_revision=self.voice_revision,
                 voice_session=self.speech_session)

    async def _confirm_voice(self, ident, request):
        await asyncio.sleep(1)
        self.voice_id = ident
        self._voice_event('confirmed', ident, request, '音色已确认切换；后续生成的回复使用新音色')

    def set_audio(self, data):
        if set(data) != {'muted'} or type(data['muted']) is not bool:
            raise denied('只允许设置 HAT 静音开关')
        self.muted = data['muted']
        self.log('audio_state', muted=self.muted,
                 message='HAT 已静音，文字仍正常返回' if self.muted else 'HAT 原生语音播放已开启')

    def set_speech(self, data):
        if set(data) != {'enabled'} or type(data['enabled']) is not bool:
            raise denied('只允许设置是否启用豆包说话')
        if not self.provider_ready:
            raise denied('请先启动AI并连接豆包')
        if self.speech['phase'] == 'pending':
            raise denied('正在等待Zero确认说话状态')
        enabled, request = data['enabled'], uuid.uuid4().hex
        self.speech = {'phase': 'pending', 'request_id': request, 'enabled': enabled,
                       'message': '正在启用说话…' if enabled else '正在关闭说话…'}
        self.log('speech_control', **self.speech)
        self.spawn(self._confirm_speech(enabled, request))

    async def _confirm_speech(self, enabled, request):
        await asyncio.sleep(0.4)
        self._voice_state(enabled, 'speech_control', request,
                          'Zero已确认：豆包说话已启用' if enabled else 'Zero已确认：豆包说话未启用，鸭叫保留')

    def _voice_state(self, enabled, source, request, message):
        self.voice_unlocked = enabled
        self.speech_revision += 1
        if self.speech['phase'] != 'pending' or request == self.speech['request_id']:
            self.speech.update(phase='applied', enabled=enabled, message=message)
        self.log('voice_state', source=source, control_request_id=request, speech_revision=self.speech_revision,
                 speech_session=self.speech_session, unlocked=enabled, message=message, speech=dict(self.speech))

    async def set_camera_mode(self, data):
        if set(data) != {'enabled'} or type(data['enabled']) is not bool:
            raise denied('只允许设置摄像头是否常开')
        if not self.running:
            self.configure({'vision_enabled': data['enabled']})
        else:
            await self._apply_camera_mode(data['enabled'])

    def _camera_event(self, **fields):
        self.camera_revision += 1
        self.log('camera_profile', **{'enabled': self.vision_enabled, 'warning': '', **fields},
                 camera_revision=self.camera_revision)

    async def _apply_camera_mode(self, enabled):
        self._camera_event(phase='preparing', enabled=enabled,
                           message='正在开启 720p / 目标15帧取景…' if enabled else '正在恢复按需取景…')
        await asyncio.sleep(1.2)
        self.vision_enabled = enabled
        if enabled:
            self._camera_event(phase='ready', quality='720p15', target_fps=15,
                               message='摄像头常开 · 720p / 目标15帧；实际帧率见视频回读')
        else:
            self._camera_event(phase='idle', message='按需取景 · 拍照时临时唤醒')

    def commit_input(self):
        if not self.provider_ready:
            raise denied('豆包会话尚未连接')
        if self.pending and not self.pending['commit'].is_set():
            self.log('input_turn_commit', reason='manual', text=self.pending['text'], item_id=self.pending['item_id'],
                     message='已手动提交本句，等待最终识别和回复。')
            self.pending['commit'].set()

    def inspect_scene(self, data):
        if set(data) != {'question'}:
            raise denied('识图只接受观察问题')
        question = data['question']
        if not isinstance(question, str) or not 1 <= len(question.strip()) <= 300:
            raise denied('观察问题需为1到300字')
        if not self.provider_ready:
            raise denied('请先启动 AI 并连接豆包')
        if not self.vision_key:
            raise denied('请先填写火山方舟视觉 KEY 并保存配置')
        if self.vision['phase'] in VISION_BUSY:
            raise denied('正在识图，请稍候')
        self.log('vision_state', phase='queued', message='已请求 Zero 拍照…', error='', observation='')
        self.spawn(self._inspect(question.strip(), 'button'))

    def load_skills(self):
        if not self.robot.online:
            self.catalog_error = '读取 robot.skills 失败：[Errno 111] Connection refused'
            self.skills, self.expressions = [], []
            self.log('catalog_error', message=self.catalog_error)
            raise denied(self.catalog_error)
        self.catalog_error = ''
        self.skills = [row['name'] for row in SKILLS] + BUILT_IN
        self.expressions = EXPRESSIONS

    def start(self):
        if self.running:
            return
        if not self.api_key:
            raise denied('请先填写并保存豆包密钥')
        with suppress(ApiError):
            self.load_skills()  # a missing catalog does not keep voice from starting
        self._clear_session()
        self.speech_session = uuid.uuid4().hex
        self.voice_revision = -1
        self.voice_state_revision += 1
        self.voice_selection = {'phase': 'idle', 'voice_id': self.voice_id, 'message': '当前音色'}
        self.speech = {'phase': 'idle', 'request_id': '', 'enabled': False, 'message': '豆包说话未启用，鸭叫保留'}
        self.vision.update(phase='idle', error='', message='视觉已就绪，可语音提问或点击拍照' if self.vision_key else
                           '视觉未配置，语音对话可正常使用')
        self.conversation.begin()
        self.worker = asyncio.create_task(self._run())
        self.log('voice_state', unlocked=False, muted=self.muted,
                 message='豆包说话默认未启用；勾选“启用说话”后播放语音，鸭叫保留')

    async def stop(self):
        tasks = [task for task in (self.worker, *self.tasks) if task is not None]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        self.provider_ready = self.voice_unlocked = False
        self.block_reason, self.pending = '', None
        self._camera_event(phase='idle', message='按需取景 · 拍照时临时唤醒')
        self.speech = {'phase': 'idle', 'request_id': '', 'enabled': False, 'message': '会话已停止'}
        self.log('voice_state', unlocked=False, message='已停止会话，权限重置')

    # ---- simulated session

    async def _run(self):
        self.log('worker_started', message='ZERO 已启动本机语音进程')
        if self.vision_enabled:
            await self._apply_camera_mode(True)
        self.log('provider_connecting', url='wss://openspeech.bytedance.com/api/v3/duplex/realtime/dialogue',
                 model='1.2.6.1')
        await asyncio.sleep(1.2)
        self.provider_ready = True
        self.log('provider_session', event='session.created', session_id=uuid.uuid4().hex)
        self._voice_state(False, 'startup', None, 'Zero已确认启动说话状态；鸭叫与电脑回听不受此开关影响')
        self.log('mic_ready', message='HAT 麦克风已开启：16kHz 单声道，Zero 直接上传豆包。')
        self.log('speaker_ready', message='HAT 扬声器待命：24kHz 单声道，按豆包语音权限播放。')
        async with asyncio.TaskGroup() as group:
            group.create_task(self._microphone())
            group.create_task(self._dialogue())

    async def _microphone(self):
        packets = 0
        while True:
            await asyncio.sleep(0.1)
            packets += 5
            dbfs = random.uniform(-26, -14) if self.user_talking else random.uniform(-58, -48)
            if self.block_reason == 'playback':
                dbfs = random.uniform(-34, -22)
            rms = 10 ** (dbfs / 20)
            peak = min(1.0, rms * random.uniform(2.5, 4))
            self.log('mic_level', rms=round(rms, 6), peak=round(peak, 6), minimum=round(-peak, 6),
                     maximum=round(peak * 0.93, 6), dbfs=round(dbfs, 1), packets=packets,
                     uploaded_seconds=round(packets * 0.02, 2), input_blocked=bool(self.block_reason),
                     block_reason=self.block_reason)

    async def _dialogue(self):
        turn = 0
        while True:
            await asyncio.sleep(2)
            while self.block_reason or self.vision['phase'] in VISION_BUSY:
                await asyncio.sleep(0.2)
            question, reply, tool = TURNS[turn % len(TURNS)]
            turn += 1
            await self._listen(question)
            await asyncio.sleep(0.5)
            if tool:
                await self._tool(*tool)
            await self._reply(reply)
            self.log('model_turn_finished', usage={'input_tokens': 120, 'output_tokens': 30})

    async def _listen(self, text):
        item, commit = 'item_' + uuid.uuid4().hex[:12], asyncio.Event()
        self.log('asr_started', item_id=item)
        self.pending = {'item_id': item, 'text': '', 'commit': commit}
        self.user_talking = True
        for part in (1, 2, 3):
            self.pending['text'] = text[:math.ceil(len(text) * part / 3)]
            self.log('transcript', text=self.pending['text'], final=False, item_id=item)
            if await self._committed(commit, 0.35):
                break
        self.user_talking = False
        if not await self._committed(commit, 1.5):
            commit.set()
            self.log('input_turn_commit', reason='timeout', text=text, item_id=item, message='停顿 1.5 秒，已自动提交本句。')
        spoken, self.pending = self.pending['text'], None
        await asyncio.sleep(0.2)
        self.log('input_turn_committed', item_id=item)
        await asyncio.sleep(0.2)
        self.log('transcript', text=spoken, final=True, item_id=item)

    @staticmethod
    async def _committed(commit, seconds):
        with suppress(TimeoutError):
            await asyncio.wait_for(commit.wait(), seconds)
        return commit.is_set()

    async def _reply(self, text):
        audio_id, message_id = uuid.uuid4().hex, 'msg_' + uuid.uuid4().hex[:12]
        blocked = not self.voice_unlocked
        seconds = max(1.2, len(text) * 0.16)
        pcm = quack_pcm(seconds)
        chunks = [pcm[at:at + 12000] for at in range(0, len(pcm), 12000)]

        def say(shown, final):
            self.log('assistant_text', text=shown, final=final, blocked=blocked, message_id=message_id,
                     audio_id=audio_id)

        say(text[:math.ceil(len(text) / 2)], False)
        if not blocked and not self.muted:
            self.spawn(self._playback(audio_id, seconds))
        for index, chunk in enumerate(chunks):
            self.relay_audio(audio_id, index, 'chunk', data=base64.b64encode(chunk).decode())
            await asyncio.sleep(0.05)
        say(text, True)
        self.relay_audio(audio_id, len(chunks), 'end')

    async def _playback(self, audio_id, seconds):
        self.block_reason = 'playback'
        self.log('speaker_playback_started', audio_id=audio_id, message='已向 HAT 播放进程写入豆包返回的音频。')
        self.log('input_gate', blocked=True, reason='playback', message='播放期间已屏蔽麦克风输入')
        until = time.monotonic() + seconds
        while time.monotonic() < until and self.voice_unlocked and not self.muted:
            await asyncio.sleep(0.05)
        self.log('speaker_playback_finished', message='HAT 播放进程已完成本段音频。')
        self.block_reason = 'tail'
        await asyncio.sleep(0.2)
        self.block_reason = ''
        self.log('input_gate', blocked=False, reason='', message='HAT 播放结束，麦克风输入已恢复')

    async def _tool(self, name, arguments):
        self.log('tool_call', name=name, arguments=arguments)
        try:
            result = (await self._inspect(arguments['question'], 'voice') if name == 'inspect_scene' else
                      await self._express(arguments['emotion']))
            self.log('tool_result', name=name, result=result)
        except ApiError as exc:
            result = {'accepted': False, 'reason': str(exc)}
            self.log('tool_denied', name=name, reason=str(exc))
        self.log('tool_feedback', name=name, call_id='call_' + uuid.uuid4().hex[:12], arguments=arguments,
                 result=result)

    async def _express(self, emotion):
        robot = self.robot
        blockers = robot.ai_blockers()
        if blockers:
            raise ApiError('AI 动作未就绪：' + '；'.join(blockers))
        if self.pad.active:
            raise ApiError('网页手柄正在占用，AI 动作暂停')
        row = EXPRESSION_BY_NAME[emotion]
        robot.do(row['silent_skill'] if self.muted else row['skill'])
        request = robot.request_id
        robot.ai_busy = True
        try:
            await asyncio.sleep(row['seconds'])
        finally:
            robot.ai_busy = False
        return {'accepted': True, 'status': 'completed', 'emotion': emotion, 'label': row['label'],
                'request_id': request, 'seconds': row['seconds'], 'silent': self.muted}

    async def _inspect(self, question, source):
        if not self.vision_key:
            return {'accepted': False, 'reason': '未配置火山方舟视觉 KEY'}
        if source == 'voice' and self.vision['phase'] in VISION_BUSY:
            return {'accepted': False, 'reason': '正在识图，请稍候'}
        capture, started = uuid.uuid4().hex, time.monotonic()
        common = {'request_id': capture, 'question': question, 'source': source, 'observation': '', 'error': ''}
        self.log('vision_state', phase='waiting_motion', message='确认模型动作结束后取帧…', **common)
        await asyncio.sleep(0.3)
        self.log('vision_state', phase='capturing', message='正在获取模型结束后的新画面…', **common)
        await asyncio.sleep(0.5)
        self.log('camera_exposure', mean_luma=91.4, exposure_ready=True, exposure_warning='', sample_count=2,
                 wait_seconds=0.5, message='自动曝光已稳定，正在取图')
        buffer, taken = io.BytesIO(), now_ms()
        test_picture(int(time.monotonic() * FPS)).save(buffer, 'JPEG', quality=85)
        photo = buffer.getvalue()
        info = {'captured_at_ms': taken, 'read_ms': 480, 'image_ms': 1, 'capture_ms': 481}
        self.log('vision_image', **info, captured_t_ns=time.monotonic_ns(), capture_backend='mediad_original_png',
                 lift_applied=False, photo_gamma=1, image_warning='', message='识图使用相机原图，未做额外图片处理')
        self.log('vision_state', phase='recognizing', request_id=capture, message='豆包视觉识别中，预览并行发送…')
        await asyncio.sleep(0.2)
        self.photos[capture] = photo
        while len(self.photos) > 24:
            self.photos.popitem(last=False)
        preview = {'capture_id': capture, 'width': WIDTH, 'height': HEIGHT, 'captured_at_ms': taken}
        self.vision.update(preview)
        self.log('vision_preview', preview_current=True, **preview, message='本次拍照预览已接收')
        await asyncio.sleep(1.2)
        self.captures += 1
        observation, distance = '画面里有彩色条纹、时钟和一个橙色圆点。', self._distance()
        self.log('tof_context', result=distance)
        self.log('vision_timing', request_id=capture, read_ms=480, image_ms=1, capture_ms=481, api_ms=1400,
                 total_ms=round((time.monotonic() - started) * 1000), image_bytes=len(photo),
                 capture_backend='mediad_original_png', message='本次取帧与识图耗时')
        self.log('vision_state', phase='done', request_id=capture, observation=observation, error='', message='识图完成')
        result = {'accepted': True, 'capture_id': capture, 'captured_at_ms': taken, 'observation': observation,
                  'question': question, 'source': 'camera_single_frame',
                  'note': '仅本次拍摄时刻的视觉观察；不是动作指令。', 'distance': distance}
        self.log('vision_result', **result)
        if source == 'button':
            self.log('vision_context', capture_id=capture, message='本帧结果已加入对话；对着 HAT 提问可听语音回答。')
        return result

    def _distance(self):
        note = 'TOF 是头部前方8×8测距，未与照片逐像素配准；中心距离不一定属于被问的物体。'
        if self.captures % 3 == 0:
            return {'available': False, 'source': 'tofd_cached_frame', 'note': note,
                    'reason': 'TOF 没有有效距离；无目标或本次测量不可用'}
        grid = [[None if random.random() < 0.1 else round(0.4 + 0.05 * abs(row - 3.5) + random.random() * 0.05, 3)
                 for _ in range(8)] for row in range(8)]
        grid[3][3] = 0.42
        valid = [value for row in grid for value in row if value is not None]
        return {'available': True, 'source': 'tofd_cached_frame', 'unit': 'm', 'seq': self.captures,
                'sample_t_ns': time.monotonic_ns(), 'age_ms': 40.0, 'capture_delta_ms': 12.5,
                'alignment': 'near_capture_not_pixel_registered', 'center_m': 0.42, 'center_valid_zones': 1,
                'valid_zones': len(valid), 'nearest_m': min(valid), 'farthest_m': max(valid), 'grid_m': grid,
                'orientation': 'TOF原生行列：第0行为上，第0列为传感器左侧；不等于照片像素坐标', 'note': note}


# ---------------------------------------------------------------- HTTP

class Server:
    def __init__(self, port, keys):
        self.port = port
        self.key = secrets.token_hex(32)  # new per process: a restart expires every session
        self.console = Console()
        self.ai = AI(self.console.robot, self.console.pad, keys)

    def app(self):
        app = web.Application(client_max_size=MAX_BODY)
        app.router.add_route('*', '/{path:.*}', self.dispatch)
        app.cleanup_ctx.append(self.background)
        return app

    async def background(self, _app):
        async def clock():
            while True:
                self.console.tick()
                await asyncio.sleep(0.05)
        task = asyncio.create_task(clock())
        yield
        task.cancel()
        await self.ai.stop()

    def mac(self, value):
        return hmac.new(self.key.encode(), value.encode(), hashlib.sha256).hexdigest()

    def identity(self, request):
        try:
            expiry, ident, signature = SimpleCookie(request.headers.get('Cookie', ''))[COOKIE].value.split('.')
            if int(expiry) > time.time() and hmac.compare_digest(signature, self.mac(f'session.{expiry}.{ident}')):
                return ident
        except (CookieError, KeyError, ValueError, TypeError):
            pass
        return None

    def owner(self, identity, data):
        client = data.get('client', '')
        if not isinstance(client, str) or not re.fullmatch(r'[A-Za-z0-9_-]{8,80}', client):
            raise ApiError('手柄会话编号无效，请重新打开此页', 400)
        return self.mac(identity + '.' + client)[:40]

    @staticmethod
    def local_host(request):
        """The IP the client used to reach us, or None when Host is a name."""
        try:
            host = urlsplit('//' + request.headers.get('Host', '')).hostname or ''
            return '127.0.0.1' if host == 'localhost' else str(ipaddress.ip_address(host))
        except ValueError:
            return None

    async def dispatch(self, request):
        self.console.tick()
        try:
            return await self.route(request)
        except (ApiError, ValueError) as exc:
            status = getattr(exc, 'status', 400)
            logging.info('%s %s -> %s %s', request.method, request.path, status, exc)
            return reply({'error': str(exc) or type(exc).__name__}, status)
        except Exception as exc:
            logging.exception('%s %s', request.method, request.path)
            return reply({'error': str(exc) or type(exc).__name__}, 503)

    async def route(self, request):
        path, post = request.path, request.method == 'POST'
        if not post and path == '/api/mobile/health':
            return reply({'ready': True, 'version': VERSION})
        if not path.startswith('/api/'):
            raise ApiError('该地址不接受写入', 405) if post else ApiError('文件不存在', 404)
        host_header = request.headers.get('Host', '')
        origin = request.headers.get('Origin')
        if origin and origin not in ('http://' + host_header, 'https://' + host_header):
            raise ApiError('该请求来自其他网页，请在鸭鸭中控内操作', 403)
        identity, ip = self.identity(request), self.local_host(request)
        if not post and path == '/api/mobile/hello':
            return self.hello(identity, ip)
        if not identity:
            raise ApiError('网页会话已过期，请刷新页面。', 401)
        if post:
            return reply(await self.post(path, identity, await read_json(request)))
        if path == '/api/mobile/camera/signal':
            return await self.camera(request, ip)
        return await self.get(request, path, ip)

    def hello(self, identity, ip):
        if ip is None:
            raise ApiError('请用鸭子的数字 IP 打开手机中控。', 403)
        response = reply({'setup_hotspot': False, 'hostname': HOSTNAME, 'addresses': [ip], 'port': self.port})
        if not identity:
            value = f'{int(time.time()) + COOKIE_AGE}.{secrets.token_hex(16)}'
            response.set_cookie(COOKIE, value + '.' + self.mac('session.' + value), max_age=COOKIE_AGE, path='/',
                                httponly=True, samesite='Strict')
        return response

    async def post(self, path, identity, data):
        console = self.console
        if path == '/api/mobile/control':
            owner = self.owner(identity, data)
            del data['client']
            return await console.control(owner, data)
        if path == '/api/mobile/release':
            return console.release(self.owner(identity, data), data)
        if path == '/api/mobile/behavior':
            return await console.behavior(data)
        if path == '/api/mobile/pickup':
            return console.pickup(data)
        if path == '/api/mobile/face-light':
            return await console.face_light(data)
        if path == '/api/mobile/shutdown':
            return console.robot.shutdown()
        if path in AI_POSTS:
            return await self.ai.command(path.removeprefix('/api/ai/'), data)
        raise ApiError('没有此接口', 404)

    async def get(self, request, path, ip):
        query, ai = request.query, self.ai
        ip = ip or request.transport.get_extra_info('sockname')[0]
        if path == '/api/mobile/status':
            return reply(self.console.status(ip))
        if path == '/api/mobile/status/stream':
            return await sse(request, self.status_rows(ip))
        if path == '/api/mobile/skills':
            return reply(self.console.catalog())
        if path == '/api/ai/status':
            return reply(ai.status())
        if path == '/api/ai/devices':
            return reply({'available': True, 'devices': [], 'route': 'Zero / HAT 麦克风与扬声器',
                          'message': 'HAT 负责实时收音和播放；中控只在点击聊天喇叭时回听豆包回复，不录音。'})
        if path == '/api/ai/vision/frame':
            photo = ai.photos.get(query.get('id', ''))
            if photo is None:
                raise ApiError('该照片已过期或尚未收到', 404)
            return web.Response(body=photo, content_type='image/jpeg', headers=NO_STORE)
        if path == '/api/ai/log':
            limit, after = min(400, max(1, int(query.get('limit', 200)))), max(0, int(query.get('after', 0)))
            rows = [event for event in ai.events if event['id'] > after][:limit]
            return reply({'events': rows, 'last': ai.counter, 'status': ai.status()})
        if path == '/api/ai/log/download':
            lines = (json.dumps({key: value for key, value in event.items() if key != 'conversation_update'},
                                ensure_ascii=False) + '\n' for event in ai.events if event['kind'] != 'mic_level')
            return web.Response(body=''.join(lines).encode(), content_type='application/x-ndjson', headers={
                **NO_STORE, 'Content-Disposition': 'attachment; filename="AI-dialogue.jsonl"'})
        if path == '/api/ai/stream':
            resume = request.headers.get('Last-Event-ID', '')
            cursor = int(resume if resume.isdigit() else query.get('after', 0))
            if query.get('instance_id', ai.instance_id) != ai.instance_id:
                cursor = 0
            return await sse(request, ai.stream(max(0, cursor)), ids=True)
        raise ApiError('没有此接口', 404)

    async def status_rows(self, ip):
        keepalive = time.monotonic() + 12
        while True:
            yield self.console.status(ip)
            if time.monotonic() >= keepalive:
                keepalive += 12
                yield None
            await asyncio.sleep(1)

    async def camera(self, request, ip):
        if request.query_string:
            raise ApiError('摄像头信令路径无效。', 400)
        hosts = request.headers.getall('Host', [])
        if len(hosts) != 1:
            raise ApiError('摄像头主机名无效。', 403)
        if request.headers.getall('Origin', []) != ['http://' + hosts[0]] or ip is None:
            raise ApiError('请从本机手机中控打开摄像头。', 403)
        ws = web.WebSocketResponse(compress=False)
        if not ws.can_prepare(request):
            raise ApiError('需要 WebSocket 摄像头信令连接。', 400)
        await ws.prepare(request)
        peer = CameraPeer(ws, self.console.robot)
        try:
            await peer.send(type='welcome', peerId=str(uuid.uuid4()))
            async for message in ws:
                if message.type != WSMsgType.TEXT:
                    continue
                try:
                    await peer.message(json.loads(message.data))
                except Exception as exc:  # a bad SDP or candidate must reach the client, not kill the socket
                    logging.exception('camera signalling')
                    await peer.send(type='error', details=str(exc))
        finally:
            await peer.close()
        return ws


AI_POSTS = {'/api/ai/' + name for name in ('configure', 'voices', 'voice', 'start', 'stop', 'audio', 'speech',
                                          'camera-mode', 'commit', 'vision', 'skills')}
NO_STORE = {'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff'}


def reply(value, status=200):
    return web.Response(body=json.dumps(value, ensure_ascii=False, allow_nan=False).encode(), status=status,
                        content_type='application/json', charset='utf-8', headers=NO_STORE)


async def read_json(request):
    if request.content_type != 'application/json' or 'Transfer-Encoding' in request.headers:
        raise ApiError('请求需要 JSON', 415)
    if not 0 < (request.content_length or 0) <= MAX_BODY:
        raise ApiError('请求大小无效', 400)
    async with asyncio.timeout(15):
        data = json.loads(await request.read())
    if not isinstance(data, dict):
        raise ApiError('请求需要 JSON 对象', 400)
    return data


async def sse(request, rows, ids=False):
    response = web.StreamResponse(headers={'Content-Type': 'text/event-stream; charset=utf-8',
                                           'Cache-Control': 'no-store', 'X-Accel-Buffering': 'no'})
    await response.prepare(request)
    try:
        async for row in rows:
            if row is None:
                await response.write(b': keepalive\n\n')
                continue
            prefix = '' if not ids else f"id: {row['id']}\n" if 'id' in row else 'event: audio\n'
            await response.write(f'{prefix}data: {json.dumps(row, ensure_ascii=False, allow_nan=False)}\n\n'.encode())
    except ConnectionResetError:
        pass
    finally:
        await rows.aclose()
    return response


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--port', type=int, default=8091)
    parser.add_argument('--no-keys', action='store_true', help='start without saved AI speech and vision keys')
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format='%(asctime)s %(message)s')
    for name in ('aioice', 'aiortc', 'aiohttp.access'):
        logging.getLogger(name).setLevel(logging.WARNING)
    codec = camera_codecs()[0].mimeType

    async def make():
        return Server(args.port, not args.no_keys).app()

    web.run_app(make(), host='0.0.0.0', port=args.port, shutdown_timeout=1, access_log=None,
                print=lambda _text: logging.info('mock robot on http://0.0.0.0:%d, camera codec %s', args.port, codec))


if __name__ == '__main__':
    main()
