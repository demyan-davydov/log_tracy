// Calls kept to one in a period: the first one runs at once, those that come during the period
// run once at its end (the last one is never lost: what it shows is the newest state).
// Sciter-free; tests: tests/js/throttle.test.mjs.
export class Throttle {
    // @param run - what a call does
    // @param period - ms
    // @param timers - { set(fn, ms) -> id, clear(id) } (by hand in tests)
    constructor(run, period, timers = { set: (fn, ms) => setTimeout(fn, ms), clear: id => clearTimeout(id) }) {
        this.run = run;
        this.period = period;
        this.timers = timers;
        this.timer = null; // the period going on
        this.waiting = false; // a call came during it
    }

    call() {
        if (this.timer !== null) {
            this.waiting = true;
            return;
        }
        this.run();
        this.startPeriod();
    }

    startPeriod() {
        this.timer = this.timers.set(() => {
            this.timer = null;
            if (!this.waiting) return;
            this.waiting = false;
            this.run();
            this.startPeriod();
        }, this.period);
    }

    // Drops a call waiting and ends the period
    cancel() {
        if (this.timer !== null) this.timers.clear(this.timer);
        this.timer = null;
        this.waiting = false;
    }
}
