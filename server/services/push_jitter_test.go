package services

import (
	"testing"
	"time"

	"github.com/commandlinecoding/elephant/server/env"
)

// A PushService with no database: the jitter is a pure calculation.
func jitterService(jitter time.Duration, pick int64) *PushService {
	p := NewPushService(true)
	p.settle = time.Second
	p.minInterval = 5 * time.Second
	p.jitter = jitter
	p.randn = func(n int64) int64 { return pick }
	return p
}

func TestMessagePingsWaitSettlePlusARandomShare(t *testing.T) {
	st := &pushState{}
	// The random pick is in [0, jitter], so the wait runs from settle to
	// settle+jitter.
	low := jitterService(10*time.Second, 0)
	if got := low.delayFor(st); got != time.Second {
		t.Errorf("smallest pick: waited %v, want %v", got, time.Second)
	}
	high := jitterService(10*time.Second, 10)
	if got := high.delayFor(st); got != 11*time.Second {
		t.Errorf("largest pick: waited %v, want %v", got, 11*time.Second)
	}
}

func TestTheRandomRangeCoversTheWholeWindow(t *testing.T) {
	p := NewPushService(true)
	p.jitter = 10 * time.Second
	var asked int64
	p.randn = func(n int64) int64 { asked = n; return 0 }
	p.delayFor(&pushState{})
	if asked != 11 {
		t.Errorf("asked for a number in [0,%d), want [0,11) so 10 is possible", asked)
	}
}

func TestNoJitterMeansTheSettleTimeExactly(t *testing.T) {
	p := jitterService(0, 7)
	p.randn = func(n int64) int64 { t.Fatal("no random number should be drawn"); return 0 }
	if got := p.delayFor(&pushState{}); got != time.Second {
		t.Errorf("waited %v, want %v", got, time.Second)
	}
}

func TestSpacingStillWinsOverJitter(t *testing.T) {
	p := jitterService(2*time.Second, 0)
	st := &pushState{last: time.Now()}
	if got := p.delayFor(st); got < p.minInterval-100*time.Millisecond {
		t.Errorf("pinged %v after the last one, want at least about %v", got, p.minInterval)
	}
}

func TestCallPingsAreNeverDelayed(t *testing.T) {
	p := jitterService(time.Hour, 0)
	// No workers: the ping is just on the queue, so it must be there at once.
	// The call runs on its own goroutine, so a delay shows as a clear failure.
	go p.NotifyCall("00000000-0000-0000-0000-000000000001")
	select {
	case job := <-p.queue:
		if job.ttl != callPingTTL {
			t.Errorf("call ping had ttl %v, want %v", job.ttl, callPingTTL)
		}
	case <-time.After(100 * time.Millisecond):
		t.Fatal("a call ping was held back by the jitter")
	}
}

func TestPushJitterReadsTheSetting(t *testing.T) {
	cases := map[string]time.Duration{
		"10":  10 * time.Second,
		"0":   0,
		"-4":  0,
		"abc": 0,
		"":    0,
		" 3 ": 3 * time.Second,
	}
	for value, want := range cases {
		old := envPushJitter()
		setEnvPushJitter(value)
		if got := PushJitter(); got != want {
			t.Errorf("PUSH_JITTER_SECONDS=%q: got %v, want %v", value, got, want)
		}
		setEnvPushJitter(old)
	}
}

func envPushJitter() string { return env.PUSH_JITTER_SECONDS }

func setEnvPushJitter(v string) { env.PUSH_JITTER_SECONDS = v }
