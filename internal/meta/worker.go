package meta

import (
	"context"
	"fmt"
	"net/netip"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/status"

	"github.com/Pradumnasaraf/vxmeta/internal/hostedpb"
)

// WorkerResolver asks the worker over the Unix socket it names with --worker=.
type WorkerResolver struct {
	conn   *grpc.ClientConn
	hosted hostedpb.HostedClient
}

// DialWorker connects to the worker's socket. The connection is made on first use, so a
// worker that restarts is reached again without restarting vxmeta.
func DialWorker(socket string) (*WorkerResolver, error) {
	conn, err := grpc.NewClient("unix://"+socket, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		return nil, fmt.Errorf("worker socket %s: %w", socket, err)
	}
	return &WorkerResolver{conn: conn, hosted: hostedpb.NewHostedClient(conn)}, nil
}

// WhoIs implements Resolver.
func (w *WorkerResolver) WhoIs(ctx context.Context, addr netip.Addr) (Machine, error) {
	placed, err := w.hosted.WhoIs(ctx, &hostedpb.WhoIsRequest{Address: addr.String()})
	if status.Code(err) == codes.NotFound {
		return Machine{}, ErrUnknownCaller
	}
	if err != nil {
		return Machine{}, err
	}
	return Machine{
		ID:     placed.GetId(),
		Name:   placed.GetName(),
		Labels: placed.GetLabels(),
		From:   placed.GetFrom(),
	}, nil
}

// Close closes the connection to the worker.
func (w *WorkerResolver) Close() error { return w.conn.Close() }
