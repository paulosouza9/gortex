//go:build !gortex_indexer_sharded || gortex_indexer_shard2

package indexer

import (
	"context"
	"errors"
	"os"
	"testing"
	"testing/synctest"
	"time"

	"github.com/stretchr/testify/require"
)

func TestIdentityBudgetOnlyExtendsTheDefault(t *testing.T) {
	ctx := t.Context()
	require.Equal(t, prefixOwnershipTimeout, identityBudget(ctx))
	require.Equal(t, prefixOwnershipTimeout, identityBudget(WithIdentityBudget(ctx, time.Second)),
		"a budget below the default never shortens it")
	require.Equal(t, 10*time.Second, identityBudget(WithIdentityBudget(ctx, 10*time.Second)))
}

// An extended identity budget lets a naming discovery slower than two seconds
// finish, while the default still fails it. Its longer wait holds one of the
// two stat slots: a default-budget caller still completes on the other slot,
// and with both held it waits its own two seconds, not the extended ten.
func TestIdentityBudgetExtendsOnlyItsCaller(t *testing.T) {
	info, err := os.Stat(t.TempDir())
	require.NoError(t, err)
	read := func(ctx context.Context, root string) trackNamingFacts {
		select {
		case <-time.After(3 * time.Second):
			return trackNamingFacts{canonical: root}
		case <-ctx.Done():
			return trackNamingFacts{err: ctx.Err()}
		}
	}
	synctest.Test(t, func(t *testing.T) {
		var allowance prefixStatAllowance
		allowance.stat = func(string) (os.FileInfo, error) { return info, nil }

		start := time.Now()
		_, err := allowance.observeNaming(t.Context(), "family", read)
		require.ErrorIs(t, err, context.DeadlineExceeded)
		require.Equal(t, prefixOwnershipTimeout, time.Since(start), "the default budget is unchanged")
		synctest.Wait() // the timed-out discovery returns its slot

		start = time.Now()
		extended := make(chan error, 1)
		go func() {
			facts, err := allowance.observeNaming(WithIdentityBudget(t.Context(), 10*time.Second), "family", read)
			if err == nil && facts.canonical != "family" {
				err = errors.New("extended discovery returned the wrong facts")
			}
			extended <- err
		}()
		synctest.Wait()

		result := allowance.observe(t.Context(), "healthy-root")
		require.NoError(t, result.err, "the other slot stays available to a default-budget caller")
		require.Zero(t, time.Since(start))

		release := make(chan struct{})
		allowance.stat = func(string) (os.FileInfo, error) {
			<-release
			return info, nil
		}
		stuck := make(chan prefixStatResult, 1)
		go func() { stuck <- allowance.observe(t.Context(), "stuck-root") }()
		synctest.Wait()
		result = allowance.observe(t.Context(), "waiting-root")
		require.ErrorIs(t, result.err, context.DeadlineExceeded)
		require.Equal(t, prefixOwnershipTimeout, time.Since(start), "a waiting caller keeps its own deadline")

		require.NoError(t, <-extended, "the extended discovery outlasts the default budget")
		require.Equal(t, 3*time.Second, time.Since(start))
		close(release)
		require.ErrorIs(t, (<-stuck).err, context.DeadlineExceeded)
	})
}

// lateTimerContext has a deadline that its own timer never reports, as for a
// caller whose worker's timer fired first.
type lateTimerContext struct {
	context.Context
	deadline time.Time
}

func (c lateTimerContext) Deadline() (time.Time, bool) { return c.deadline, true }

// Naming discovery ignores a failed Git inventory, because a root need not be a
// Git repository. When the worker's deadline cut Git off, its facts must not be
// accepted, or a linked worktree is named as if it were an ordinary directory.
func TestNamingCutOffByItsWorkerDeadlineIsRefused(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var allowance prefixStatAllowance
		ctx := lateTimerContext{t.Context(), time.Now().Add(time.Second)}
		_, err := allowance.observeNaming(ctx, "family", func(ctx context.Context, root string) trackNamingFacts {
			<-ctx.Done() // Git is killed at the discovery deadline
			return trackNamingFacts{canonical: root}
		})
		require.ErrorIs(t, err, context.DeadlineExceeded)
	})
}
