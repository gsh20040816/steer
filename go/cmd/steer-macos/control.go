// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	coreapply "github.com/gsh20040816/steer/go/internal/apply"
	"github.com/gsh20040816/steer/go/internal/compiler"
	model "github.com/gsh20040816/steer/go/internal/intent"
	macosplatform "github.com/gsh20040816/steer/go/internal/platform/macos"
	"github.com/gsh20040816/steer/go/internal/probe"
	"github.com/gsh20040816/steer/go/internal/subscription"
	"github.com/gsh20040816/steer/go/internal/telemetry"
	"github.com/gsh20040816/steer/go/internal/uistate"
)

const (
	controlSchemaVersion    = 1
	defaultControlSocket    = "/var/run/steer/control.sock"
	maxControlDocument      = 4 << 20
	maxControlMessage       = 8 << 20
	maxControlConnections   = 8
	controlDeadline         = 2 * time.Minute
	telemetryTimeout        = 2500 * time.Millisecond
	controlRevisionConflict = "REVISION_CONFLICT"
	controlRevisionRequired = "EXPECTED_REVISION_REQUIRED"
)

type controlRequest struct {
	SchemaVersion    int    `json:"schema_version"`
	Operation        string `json:"operation"`
	Document         string `json:"document,omitempty"`
	ExpectedRevision string `json:"expected_revision,omitempty"`
	ID               string `json:"id,omitempty"`
	Kind             string `json:"kind,omitempty"`
	NodeID           string `json:"node_id,omitempty"`
	RouteID          string `json:"route_id,omitempty"`
	ConnectionID     string `json:"connection_id,omitempty"`
	Group            string `json:"group,omitempty"`
	Target           string `json:"target,omitempty"`
	TimeoutMS        int    `json:"timeout_ms,omitempty"`
	Download         bool   `json:"download,omitempty"`
	Enabled          *bool  `json:"enabled,omitempty"`
}

type controlResponse struct {
	SchemaVersion int                   `json:"schema_version"`
	OK            bool                  `json:"ok"`
	Saved         bool                  `json:"saved"`
	Applied       bool                  `json:"applied"`
	Revision      string                `json:"revision,omitempty"`
	Status        *macosplatform.Status `json:"status,omitempty"`
	Validation    *model.Validation     `json:"validation,omitempty"`
	ApplyResult   *coreapply.Result     `json:"apply_result,omitempty"`
	Telemetry     *telemetry.Snapshot   `json:"telemetry,omitempty"`
	Payload       json.RawMessage       `json:"payload,omitempty"`
	ErrorCode     string                `json:"error_code,omitempty"`
	Error         string                `json:"error,omitempty"`
}

type controlService struct {
	configPath       string
	adminGID         int
	options          macosplatform.BackendOptions
	mu               sync.Mutex
	write            func(string, []byte, int) error
	revision         func(string) (string, error)
	apply            func(model.Intent, macosplatform.BackendOptions) (coreapply.Result, error)
	status           func(macosplatform.BackendOptions) macosplatform.Status
	probe            func(context.Context, string, macosplatform.BackendOptions, probeSelection) (probeResponse, error)
	collectTelemetry func(context.Context, string) telemetry.Snapshot
	closeConnection  func(context.Context, string, string) error
	selectProxy      func(context.Context, string, string, string) error
	testProxyDelay   func(context.Context, string, string, string, time.Duration) (int, error)
	testGroupDelay   func(context.Context, string, string, string, time.Duration) (map[string]int, error)
}

func runControlClient(args []string, stdout io.Writer) error {
	flags := flag.NewFlagSet("control", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	socketPath := flags.String("socket", defaultControlSocket, "root control service socket")
	operation := flags.String("operation", "", "restricted control operation")
	inputPath := flags.String("input", "", "canonical JSON input file")
	expectedRevision := flags.String("expected-revision", "", "expected Saved configuration revision")
	id := flags.String("id", "", "subscription ID for a restricted subscription operation")
	enabledText := flags.String("enabled", "", "desired enabled state: true or false")
	nodeID := flags.String("node", "", "stale node ID for a restricted subscription operation")
	connectionID := flags.String("connection-id", "", "connection ID to close (empty closes all)")
	group := flags.String("group", "", "selector group tag for select-proxy or delay-test")
	target := flags.String("target", "", "target proxy tag for select-proxy or delay-test")
	timeoutMS := flags.Int("timeout-ms", 0, "timeout in milliseconds for delay-test")
	if err := flags.Parse(args); err != nil {
		return err
	}
	allowed := *operation == "status" || *operation == "state" || *operation == "diff" || *operation == "set-enabled" || *operation == "save" || *operation == "apply" ||
		*operation == "telemetry" || *operation == "close-connection" || *operation == "select-proxy" || *operation == "delay-test" ||
		*operation == "subscription-update" || *operation == "subscription-clean" || *operation == "subscription-nodes" || *operation == "subscription-node-set"
	if flags.NArg() != 0 || !allowed {
		return errors.New("control requires a supported restricted operation")
	}
	var document []byte
	var err error
	if *operation == "save" || *operation == "apply" {
		if *inputPath == "" || *expectedRevision == "" {
			return errors.New("control save/apply requires --input and --expected-revision")
		}
		document, err = readLimitedFile(*inputPath, maxControlDocument)
		if err != nil {
			return fmt.Errorf("read control input: %w", err)
		}
	} else if *operation == "diff" && *inputPath != "" {
		document, err = readLimitedFile(*inputPath, maxControlDocument)
		if err != nil {
			return fmt.Errorf("read control input: %w", err)
		}
	} else if *operation == "select-proxy" && (strings.TrimSpace(*group) == "" || strings.TrimSpace(*target) == "") {
		return errors.New("control select-proxy requires --group and --target")
	} else if *operation == "delay-test" && strings.TrimSpace(*group) == "" && strings.TrimSpace(*target) == "" {
		return errors.New("control delay-test requires --group or --target")
	} else if (*operation == "subscription-update" || *operation == "subscription-clean" || *operation == "subscription-node-set") &&
		(*id == "" || (*operation != "subscription-update" && *nodeID == "")) {
		return errors.New("control subscription operation requires --id; clean and node-set also require --node")
	}
	request := controlRequest{
		SchemaVersion: controlSchemaVersion, Operation: *operation, Document: string(document),
		ExpectedRevision: *expectedRevision, ID: *id, NodeID: *nodeID,
		ConnectionID: *connectionID, Group: *group, Target: *target,
		TimeoutMS: *timeoutMS,
	}
	if *operation == "set-enabled" || *operation == "subscription-node-set" {
		if *enabledText != "true" && *enabledText != "false" {
			return fmt.Errorf("%s requires --enabled true or false", *operation)
		}
		enabled := *enabledText == "true"
		request.Enabled = &enabled
	}
	response, err := sendControlRequest(*socketPath, request)
	if err != nil {
		return err
	}
	writeErr := writeJSON(stdout, response)
	if writeErr != nil {
		return writeErr
	}
	if !response.OK {
		if response.Error == "" {
			response.Error = "control operation failed"
		}
		return errors.New(response.Error)
	}
	return nil
}

func sendControlRequest(socketPath string, request controlRequest) (controlResponse, error) {
	encoded, err := json.Marshal(request)
	if err != nil {
		return controlResponse{}, err
	}
	connection, err := net.DialTimeout("unix", socketPath, 5*time.Second)
	if err != nil {
		return controlResponse{}, fmt.Errorf("connect to Steer control service: %w", err)
	}
	defer connection.Close()
	if err := connection.SetDeadline(time.Now().Add(controlDeadline)); err != nil {
		return controlResponse{}, err
	}
	if _, err := connection.Write(append(encoded, '\n')); err != nil {
		return controlResponse{}, fmt.Errorf("send control request: %w", err)
	}
	if err := connection.(*net.UnixConn).CloseWrite(); err != nil {
		return controlResponse{}, fmt.Errorf("finish control request: %w", err)
	}
	responseData, err := io.ReadAll(io.LimitReader(connection, maxControlMessage+1))
	if err != nil {
		return controlResponse{}, fmt.Errorf("read control response: %w", err)
	}
	if len(responseData) > maxControlMessage {
		return controlResponse{}, errors.New("control response exceeded size limit")
	}
	var response controlResponse
	if err := decodeStrictJSON(responseData, &response); err != nil {
		return controlResponse{}, fmt.Errorf("decode control response: %w", err)
	}
	if response.SchemaVersion != controlSchemaVersion {
		return controlResponse{}, fmt.Errorf("unsupported control response schema %d", response.SchemaVersion)
	}
	return response, nil
}

func runControlService(args []string) error {
	flags := flag.NewFlagSet("_control", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	socketPath := flags.String("socket", defaultControlSocket, "root control service socket")
	configPath := flags.String("config", defaultConfigPath, "canonical JSON configuration")
	options := bindBackendFlags(flags)
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("_control accepts flags only")
	}
	if os.Geteuid() != 0 {
		return errors.New("Steer control service must run as root")
	}
	// A failed migration leaves schema 9 in place; the GUI still needs the
	// control service to show the validation errors.
	if err := migrateLocked(*configPath, options.value()); err != nil {
		fmt.Fprintln(os.Stderr, err)
	}
	adminGID, err := lookupAdminGID()
	if err != nil {
		return err
	}
	if err := prepareControlSocketPath(*socketPath); err != nil {
		return err
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: *socketPath, Net: "unix"})
	if err != nil {
		return fmt.Errorf("listen on Steer control socket: %w", err)
	}
	defer listener.Close()
	defer os.Remove(*socketPath)
	if err := os.Chown(*socketPath, 0, adminGID); err != nil {
		return fmt.Errorf("set control socket owner: %w", err)
	}
	if err := os.Chmod(*socketPath, 0o660); err != nil {
		return fmt.Errorf("set control socket mode: %w", err)
	}
	service := &controlService{configPath: *configPath, adminGID: adminGID, options: options.value()}
	watchCtx, stopWatch := context.WithCancel(context.Background())
	defer stopWatch()
	go watchDNSRecovery(watchCtx, options.value())
	connections := make(chan struct{}, maxControlConnections)
	for {
		connection, err := listener.AcceptUnix()
		if err != nil {
			return fmt.Errorf("accept control connection: %w", err)
		}
		select {
		case connections <- struct{}{}:
			go func() {
				defer func() { <-connections }()
				service.serve(connection)
			}()
		default:
			_ = connection.Close()
		}
	}
}

func (service *controlService) serve(connection *net.UnixConn) {
	defer connection.Close()
	_ = connection.SetDeadline(time.Now().Add(controlDeadline))
	uid, groups, err := peerCredentials(connection)
	if err != nil || !authorizedControlPeer(uid, groups, uint32(service.adminGID)) {
		service.writeResponse(connection, controlResponse{SchemaVersion: controlSchemaVersion, Error: "control access denied"})
		return
	}
	limited := io.LimitReader(connection, maxControlMessage+1)
	data, err := io.ReadAll(limited)
	if err != nil || len(data) > maxControlMessage {
		service.writeResponse(connection, controlResponse{SchemaVersion: controlSchemaVersion, Error: "invalid control request"})
		return
	}
	var request controlRequest
	if err := decodeStrictJSON(data, &request); err != nil {
		service.writeResponse(connection, controlResponse{SchemaVersion: controlSchemaVersion, Error: "invalid control request: " + err.Error()})
		return
	}
	response := service.handle(request)
	service.writeResponse(connection, response)
}

func (service *controlService) handle(request controlRequest) controlResponse {
	response := controlResponse{SchemaVersion: controlSchemaVersion}
	if request.SchemaVersion != controlSchemaVersion {
		response.Error = fmt.Sprintf("unsupported control request schema %d", request.SchemaVersion)
		return response
	}
	switch request.Operation {
	case "telemetry", "close-connection", "select-proxy", "delay-test":
		return service.handleTelemetryOperation(request)
	case "status", "state", "diff", "set-enabled", "save", "apply", "probe", "diagnostics", "probe-results",
		"subscription-update", "subscription-clean", "subscription-nodes", "subscription-node-set":
	default:
		response.Error = "unsupported control operation"
		return response
	}
	service.mu.Lock()
	defer service.mu.Unlock()
	service.setDefaults()
	if service.options.RunDirectory != "" {
		lock, err := acquireLock(service.options.RunDirectory)
		if err != nil {
			response.Error = err.Error()
			return response
		}
		defer lock.Close()
	}
	if request.Operation != "set-enabled" && request.Operation != "subscription-node-set" && request.Enabled != nil {
		response.Error = "enabled is only accepted by set-enabled and subscription-node-set"
		return response
	}
	if request.Operation == "status" || request.Operation == "state" || request.Operation == "set-enabled" {
		if request.Document != "" || request.ExpectedRevision != "" || request.ID != "" || request.Kind != "" || request.NodeID != "" || request.RouteID != "" || request.ConnectionID != "" || request.Group != "" || request.Target != "" || request.Download {
			response.Error = "unexpected operation arguments"
			return response
		}
		if request.Operation == "status" {
			status := service.readRuntimeStatus()
			response.Status = &status
			response.OK = true
			return response
		}
		if request.Operation == "state" {
			response.Payload, _ = json.Marshal(readUIState(service.configPath, service.options))
			response.OK = true
			return response
		}
		if request.Enabled == nil {
			response.Error = "set-enabled requires enabled"
			return response
		}
		// Read and change only the desired state while holding the same lock as
		// subscription inventory updates. Never accept a client's stale document.
		value, err := loadConfig(service.configPath)
		if err != nil {
			response.Error = err.Error()
			return response
		}
		value.Main.Enabled = *request.Enabled
		var encoded bytes.Buffer
		if err := model.EncodeJSON(&encoded, value); err != nil {
			response.Error = err.Error()
			return response
		}
		response.Payload = json.RawMessage(encoded.Bytes())
		return service.saveConfiguration(response, value, encoded.Bytes(), true)
	}
	if request.Operation == "diff" {
		if request.ExpectedRevision != "" || request.ID != "" || request.Kind != "" || request.NodeID != "" || request.RouteID != "" || request.ConnectionID != "" || request.Group != "" || request.Target != "" || request.TimeoutMS != 0 || request.Download {
			response.Error = "diff accepts only document"
			return response
		}
		var cand model.Intent
		var err error
		if strings.TrimSpace(request.Document) != "" {
			cand, err = model.DecodeJSON(strings.NewReader(request.Document))
		} else {
			cand, err = loadConfig(service.configPath)
		}
		if err != nil {
			response.Error = err.Error()
			return response
		}
		if completed, compErr := macosplatform.SavedStore(service.configPath, service.options.StateDirectory).Complete(cand); compErr == nil {
			cand = completed
		}
		active := macosplatform.ReadActiveIntent(service.options)
		opts := compiler.Options{
			StateDirectory:   service.options.StateDirectory,
			GeoDataDirectory: service.options.GeoDataDirectory,
			Target:           macosplatform.NewPlan(cand).CompilerTarget(),
		}
		diff := uistate.BuildDiff(active, cand, opts)
		payload, err := json.Marshal(diff)
		if err != nil {
			response.Error = err.Error()
			return response
		}
		response.Payload = payload
		response.OK = true
		return response
	}
	if request.Operation == "diagnostics" {
		if request.Document != "" || request.ExpectedRevision != "" || request.ID != "" || request.Kind != "" || request.NodeID != "" || request.RouteID != "" || request.ConnectionID != "" || request.Group != "" || request.Target != "" || request.Download {
			response.Error = "diagnostics accepts no operation arguments"
			return response
		}
		diagnostics := macosplatform.ReadDiagnostics(service.configPath, service.options)
		payload, err := json.Marshal(diagnostics)
		if err != nil {
			response.Error = "encode diagnostics: " + err.Error()
			return response
		}
		response.Payload = payload
		response.OK = true
		return response
	}
	if request.Operation == "probe-results" {
		if request.Document != "" || request.ExpectedRevision != "" || request.ID != "" || request.Kind != "" || request.NodeID != "" || request.RouteID != "" || request.ConnectionID != "" || request.Group != "" || request.Target != "" || request.Download {
			response.Error = "probe-results accepts no operation arguments"
			return response
		}
		results := macosplatform.ReadLatestProbeResults(service.configPath, service.options)
		payload, err := json.Marshal(results)
		if err != nil {
			response.Error = "encode latest probe results: " + err.Error()
			return response
		}
		response.Payload = payload
		response.OK = true
		return response
	}
	if request.Operation == "probe" {
		if request.Document != "" || request.ExpectedRevision != "" || request.ID != "" || request.ConnectionID != "" || request.Group != "" || request.Target != "" || request.TimeoutMS != 0 {
			response.Error = "probe accepts only kind, node_id, route_id and download"
			return response
		}
		selection := probeSelection{
			Kind: request.Kind, NodeID: request.NodeID, RouteID: request.RouteID, Download: request.Download,
		}
		if err := selection.validate(); err != nil {
			response.Error = err.Error()
			return response
		}
		ctx, cancel := context.WithTimeout(context.Background(), controlDeadline)
		defer cancel()
		report, probeErr := service.probe(ctx, service.configPath, service.options, selection)
		if probeErr != nil {
			_ = macosplatform.SaveTestFailure(
				service.configPath, service.options,
				probeScope(selection), probeObjectID(selection), probeReportKind(selection), probeErr,
			)
		} else {
			_ = macosplatform.SaveTestReport(service.options, report.TestReport)
		}
		results := macosplatform.ReadLatestProbeResults(service.configPath, service.options)
		latest, ok := probe.FindLatestProbeResult(results, probeScope(selection), probeObjectID(selection), probeReportKind(selection))
		if !ok {
			if probeErr != nil {
				response.Error = probeErr.Error()
			} else {
				response.Error = "latest probe result was not persisted"
			}
			return response
		}
		payload, marshalErr := json.Marshal(latest)
		if marshalErr != nil {
			response.Error = "encode latest probe result: " + marshalErr.Error()
			return response
		}
		response.Payload = payload
		response.OK = true
		return response
	}
	if strings.HasPrefix(request.Operation, "subscription-") {
		return service.handleSubscription(request)
	}
	if request.ConnectionID != "" || request.Group != "" || request.Target != "" {
		response.Error = "unexpected operation arguments"
		return response
	}
	if len(request.Document) == 0 || len(request.Document) > maxControlDocument {
		response.Error = "canonical configuration is empty or exceeds the size limit"
		return response
	}
	if request.ExpectedRevision == "" {
		response.ErrorCode = controlRevisionRequired
		response.Error = "expected Saved configuration revision is required"
		return response
	}
	currentRevision, err := service.revision(service.configPath)
	if err != nil {
		response.Error = err.Error()
		return response
	}
	if currentRevision != request.ExpectedRevision {
		response.Revision = currentRevision
		response.ErrorCode = controlRevisionConflict
		response.Error = "configuration revision conflict"
		return response
	}
	document := normalizedControlDocument([]byte(request.Document))
	config, err := model.DecodeJSON(bytes.NewReader(document))
	if err != nil {
		response.Error = "decode canonical configuration: " + err.Error()
		return response
	}
	return service.saveConfiguration(response, config, document, request.Operation == "apply")
}

// saveConfiguration validates config with the stored subscription nodes,
// writes document, which encodes config and ends in a newline, and applies
// it when apply is set. The caller holds the operation lock.
func (service *controlService) saveConfiguration(response controlResponse, config model.Intent, document []byte, apply bool) controlResponse {
	// The document never contains subscription nodes; the stored ones are
	// attached so validation and Apply see the complete Saved Intent.
	store := macosplatform.SavedStore(service.configPath, service.options.StateDirectory)
	value, err := store.Complete(config)
	var validationErr macosplatform.ValidationError
	if errors.As(err, &validationErr) {
		response.Validation = &validationErr.Validation
		response.Error = fmt.Sprintf("canonical configuration has %d validation error(s)", len(validationErr.Validation.Errors))
		return response
	}
	if err != nil {
		response.Error = err.Error()
		return response
	}
	validation := macosplatform.ValidateWithGeoDataDirectory(value, service.options.GeoDataDirectory)
	response.Validation = &validation
	if !validation.OK {
		response.Error = fmt.Sprintf("canonical configuration has %d validation error(s)", len(validation.Errors))
		return response
	}
	if err := service.write(service.configPath, document, service.adminGID); err != nil {
		response.Error = err.Error()
		return response
	}
	// A deleted subscription takes its stored nodes with it. Orphans are
	// never attached, so a failed removal is only retried later.
	_ = store.RemoveOrphanNodes(config)
	response.Saved = true
	response.Revision = controlRevision(document)
	if apply {
		result, err := service.apply(value, service.options)
		response.ApplyResult = &result
		if err != nil {
			status := service.readRuntimeStatus()
			response.Status = &status
			response.Error = err.Error()
			return response
		}
		response.Applied = true
		status := service.readRuntimeStatus()
		response.Status = &status
	}
	response.OK = true
	return response
}

// handleSubscription runs the subscription operations. They write only the
// node store and status snapshots, never config.json, and never apply.
func (service *controlService) handleSubscription(request controlRequest) controlResponse {
	response := controlResponse{SchemaVersion: controlSchemaVersion}
	nodeOperation := request.Operation == "subscription-clean" || request.Operation == "subscription-node-set"
	if request.Document != "" || request.ExpectedRevision != "" || request.Kind != "" || request.RouteID != "" || request.ConnectionID != "" || request.Group != "" || request.Target != "" || request.Download ||
		(nodeOperation && (request.ID == "" || request.NodeID == "")) ||
		(!nodeOperation && request.NodeID != "") || (request.Operation == "subscription-node-set" && request.Enabled == nil) {
		response.Error = "unexpected operation arguments"
		return response
	}
	fail := func(err error) controlResponse {
		payload := subscription.ErrorPayloadOf(err)
		response.ErrorCode, response.Error, response.Validation = payload.ErrorCode, payload.Error, payload.Validation
		return response
	}
	stateDirectory := service.options.StateDirectory
	var snapshots []macosplatform.SubscriptionSnapshot
	var err error
	switch request.Operation {
	case "subscription-nodes":
		list, err := macosplatform.ListSubscriptionNodes(service.configPath, stateDirectory, request.ID)
		if err != nil {
			return fail(err)
		}
		response.Payload, _ = json.Marshal(list)
		response.OK = true
		return response
	case "subscription-node-set":
		err = macosplatform.SetSubscriptionNodeEnabled(service.configPath, stateDirectory, request.ID, request.NodeID, *request.Enabled)
	case "subscription-clean":
		err = macosplatform.CleanSubscriptionNode(service.configPath, stateDirectory, request.ID, request.NodeID)
	default:
		snapshots, err = macosplatform.UpdateConfiguredSubscriptions(context.Background(), &http.Client{Timeout: 30 * time.Second}, service.configPath, stateDirectory, request.ID)
	}
	if os.Geteuid() == 0 {
		if permissionErr := setSubscriptionUpdatePermissions(stateDirectory, service.adminGID, snapshots, err); permissionErr != nil {
			return fail(permissionErr)
		}
	}
	if err != nil {
		return fail(err)
	}
	if request.Operation == "subscription-node-set" {
		list, err := macosplatform.ListSubscriptionNodes(service.configPath, stateDirectory, "")
		if err != nil {
			return fail(err)
		}
		response.Payload, _ = json.Marshal(list)
		response.OK = true
		return response
	}
	statuses, err := macosplatform.ReadSubscriptionStatus(service.configPath, stateDirectory)
	if err != nil {
		return fail(err)
	}
	response.Payload, _ = json.Marshal(struct {
		Subscriptions []macosplatform.SubscriptionStatus `json:"subscriptions"`
	}{statuses})
	response.OK = true
	return response
}

func probeScope(selection probeSelection) string {
	if selection.NodeID != "" {
		return "nodes"
	}
	if selection.RouteID != "" {
		return "routes"
	}
	return "overview"
}

func probeObjectID(selection probeSelection) string {
	if selection.NodeID != "" {
		return selection.NodeID
	}
	return selection.RouteID
}

func probeReportKind(selection probeSelection) string {
	if selection.NodeID == "" && selection.RouteID == "" {
		return selection.Kind
	}
	if selection.Download {
		return "download"
	}
	return "connect"
}

func (service *controlService) readRuntimeStatus() macosplatform.Status {
	return service.status(service.options)
}

// setDefaults fills the operation hooks that tests replace with fakes.
func (service *controlService) setDefaults() {
	if service.write == nil {
		service.write = writeControlConfiguration
	}
	if service.revision == nil {
		service.revision = currentControlRevision
	}
	if service.apply == nil {
		service.apply = func(value model.Intent, options macosplatform.BackendOptions) (coreapply.Result, error) {
			return applyControlConfiguration(service.configPath, value, options)
		}
	}
	if service.status == nil {
		service.status = func(options macosplatform.BackendOptions) macosplatform.Status {
			return macosplatform.NewBackend(macosplatform.ExecRunner{}, model.Intent{}, options).ReadStatus(context.Background())
		}
	}
	if service.probe == nil {
		service.probe = performProbe
	}
	if service.collectTelemetry == nil {
		service.collectTelemetry = telemetry.Collect
	}
	if service.closeConnection == nil {
		service.closeConnection = telemetry.CloseConnection
	}
	if service.selectProxy == nil {
		service.selectProxy = telemetry.SelectProxy
	}
	if service.testProxyDelay == nil {
		service.testProxyDelay = telemetry.TestProxyDelay
	}
	if service.testGroupDelay == nil {
		service.testGroupDelay = telemetry.TestGroupDelay
	}
}

func (service *controlService) handleTelemetryOperation(request controlRequest) controlResponse {
	response := controlResponse{SchemaVersion: controlSchemaVersion}
	if request.Document != "" || request.ExpectedRevision != "" || request.ID != "" ||
		request.Kind != "" || request.NodeID != "" || request.RouteID != "" || request.Download || request.Enabled != nil {
		response.Error = "unexpected operation arguments"
		return response
	}
	service.mu.Lock()
	service.setDefaults()
	collectFn := service.collectTelemetry
	closeFn := service.closeConnection
	selectFn := service.selectProxy
	proxyDelayFn := service.testProxyDelay
	groupDelayFn := service.testGroupDelay
	service.mu.Unlock()

	ctxTimeout := telemetryTimeout
	if request.Operation == "delay-test" {
		wait := telemetry.DefaultDelayTimeout
		if request.TimeoutMS > 0 {
			wait = time.Duration(request.TimeoutMS) * time.Millisecond
		}
		ctxTimeout = wait + 3*time.Second
	}
	ctx, cancel := context.WithTimeout(context.Background(), ctxTimeout)
	defer cancel()

	switch request.Operation {
	case "telemetry":
		if request.ConnectionID != "" || request.Group != "" || request.Target != "" || request.TimeoutMS != 0 {
			response.Error = "telemetry accepts no operation arguments"
			return response
		}
		snap := collectFn(ctx, telemetry.DefaultClashAddr)
		response.OK = true
		response.Telemetry = &snap
		return response
	case "close-connection":
		if request.Group != "" || request.Target != "" || request.TimeoutMS != 0 {
			response.Error = "close-connection accepts only connection_id"
			return response
		}
		if err := closeFn(ctx, telemetry.DefaultClashAddr, request.ConnectionID); err != nil {
			response.Error = err.Error()
			return response
		}
		response.OK = true
		return response
	case "select-proxy":
		if request.ConnectionID != "" || request.TimeoutMS != 0 {
			response.Error = "select-proxy accepts only group and target"
			return response
		}
		if err := selectFn(ctx, telemetry.DefaultClashAddr, request.Group, request.Target); err != nil {
			response.Error = err.Error()
			return response
		}
		response.OK = true
		return response
	case "delay-test":
		if request.ConnectionID != "" {
			response.Error = "delay-test accepts only group, target, and timeout_ms"
			return response
		}
		probeURL := ""
		if active := macosplatform.ReadActiveIntent(service.options); active != nil && strings.TrimSpace(active.Main.ProbeProxyURL) != "" {
			probeURL = active.Main.ProbeProxyURL
		} else if saved, err := loadConfig(service.configPath); err == nil && strings.TrimSpace(saved.Main.ProbeProxyURL) != "" {
			probeURL = saved.Main.ProbeProxyURL
		}
		timeout := time.Duration(request.TimeoutMS) * time.Millisecond
		var payload any
		if strings.TrimSpace(request.Group) != "" {
			delays, err := groupDelayFn(ctx, telemetry.DefaultClashAddr, request.Group, probeURL, timeout)
			if err != nil {
				response.Error = err.Error()
				return response
			}
			payload = map[string]any{"group": strings.TrimSpace(request.Group), "delays": delays}
		} else if strings.TrimSpace(request.Target) != "" {
			delayMS, err := proxyDelayFn(ctx, telemetry.DefaultClashAddr, request.Target, probeURL, timeout)
			if err != nil {
				response.Error = err.Error()
				return response
			}
			payload = map[string]any{
				"target":   strings.TrimSpace(request.Target),
				"delay_ms": delayMS,
				"delays":   map[string]int{strings.TrimSpace(request.Target): delayMS},
			}
		} else {
			response.Error = "delay-test requires group or target"
			return response
		}
		raw, err := json.Marshal(payload)
		if err != nil {
			response.Error = err.Error()
			return response
		}
		response.OK = true
		response.Payload = raw
		return response
	default:
		response.Error = "unsupported control operation"
		return response
	}
}

func controlRevision(content []byte) string {
	sum := sha256.Sum256(content)
	return "sha256-" + hex.EncodeToString(sum[:])
}

func currentControlRevision(path string) (string, error) {
	content, err := readLimitedFile(path, maxControlDocument)
	if err != nil {
		return "", fmt.Errorf("read current Saved configuration revision: %w", err)
	}
	return controlRevision(content), nil
}

func normalizedControlDocument(content []byte) []byte {
	if len(content) > 0 && content[len(content)-1] == '\n' {
		return content
	}
	return append(append([]byte{}, content...), '\n')
}

func setControlConfigurationPermissions(path string, adminGID int) error {
	if err := os.Chown(path, 0, adminGID); err != nil {
		return fmt.Errorf("set canonical configuration owner: %w", err)
	}
	if err := os.Chmod(path, 0o640); err != nil {
		return fmt.Errorf("set canonical configuration mode: %w", err)
	}
	return nil
}

func setControlStatePermissions(path string, adminGID int) error {
	if err := os.Chown(filepath.Dir(path), 0, adminGID); err != nil {
		return fmt.Errorf("set subscription state directory owner: %w", err)
	}
	if err := os.Chmod(filepath.Dir(path), 0o750); err != nil {
		return fmt.Errorf("set subscription state directory mode: %w", err)
	}
	if err := os.Chown(path, 0, adminGID); err != nil {
		return fmt.Errorf("set subscription state owner: %w", err)
	}
	if err := os.Chmod(path, 0o640); err != nil {
		return fmt.Errorf("set subscription state mode: %w", err)
	}
	return nil
}

// setSubscriptionUpdatePermissions hands every file a subscription operation
// wrote back to the admin group: the node store and the status snapshots,
// including those of failed fetches.
func setSubscriptionUpdatePermissions(stateDirectory string, adminGID int, snapshots []macosplatform.SubscriptionSnapshot, updateErr error) error {
	if err := setNodeStorePermissions(stateDirectory, adminGID); err != nil {
		return err
	}
	ids := make([]string, 0, len(snapshots))
	for _, snapshot := range snapshots {
		ids = append(ids, snapshot.SubscriptionID)
	}
	failures := []error{updateErr}
	if joined, ok := updateErr.(interface{ Unwrap() []error }); ok {
		failures = joined.Unwrap()
	}
	for _, failure := range failures {
		var typed macosplatform.SubscriptionUpdateError
		if errors.As(failure, &typed) {
			ids = append(ids, typed.SubscriptionID)
		}
	}
	for _, id := range ids {
		path := filepath.Join(stateDirectory, "subscriptions", id+".json")
		if _, err := os.Stat(path); os.IsNotExist(err) {
			continue
		}
		if err := setControlStatePermissions(path, adminGID); err != nil {
			return err
		}
	}
	return nil
}

// setSnapshotPermissions hands every subscription status snapshot back to the
// admin group. Migration rewrites the snapshots of all subscriptions at once.
func setSnapshotPermissions(stateDirectory string, adminGID int) error {
	directory := filepath.Join(stateDirectory, "subscriptions")
	entries, err := os.ReadDir(directory)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("list subscription state: %w", err)
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") || strings.HasPrefix(entry.Name(), ".") {
			continue
		}
		if err := setControlStatePermissions(filepath.Join(directory, entry.Name()), adminGID); err != nil {
			return err
		}
	}
	return nil
}

// setNodeStorePermissions makes the subscription node store readable by the
// admin group, like config.json, so the unprivileged GUI can read status.
func setNodeStorePermissions(stateDirectory string, adminGID int) error {
	directory := subscription.NodeDirectory(stateDirectory)
	entries, err := os.ReadDir(directory)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("list subscription node store: %w", err)
	}
	if err := os.Chown(directory, 0, adminGID); err != nil {
		return fmt.Errorf("set subscription node store owner: %w", err)
	}
	if err := os.Chmod(directory, 0o750); err != nil {
		return fmt.Errorf("set subscription node store mode: %w", err)
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") || strings.HasPrefix(entry.Name(), ".") {
			continue
		}
		path := filepath.Join(directory, entry.Name())
		if err := os.Chown(path, 0, adminGID); err != nil {
			return fmt.Errorf("set subscription node file owner: %w", err)
		}
		if err := os.Chmod(path, 0o640); err != nil {
			return fmt.Errorf("set subscription node file mode: %w", err)
		}
	}
	return nil
}

func applyControlConfiguration(configPath string, value model.Intent, options macosplatform.BackendOptions) (coreapply.Result, error) {
	return recordApplyOperation(options.RunDirectory, func() (coreapply.Result, error) {
		return applyAndPrune(value, configPath, options)
	})
}

func (service *controlService) writeResponse(writer io.Writer, response controlResponse) {
	_ = json.NewEncoder(writer).Encode(response)
}

func authorizedControlPeer(uid uint32, groups []uint32, adminGID uint32) bool {
	if uid == 0 {
		return true
	}
	for _, group := range groups {
		if group == adminGID {
			return true
		}
	}
	return false
}

func lookupAdminGID() (int, error) {
	group, err := user.LookupGroup("admin")
	if err != nil {
		return 0, fmt.Errorf("look up macOS admin group: %w", err)
	}
	gid, err := strconv.Atoi(group.Gid)
	if err != nil || gid <= 0 {
		return 0, fmt.Errorf("invalid macOS admin group id %q", group.Gid)
	}
	return gid, nil
}

func prepareControlSocketPath(socketPath string) error {
	if !filepath.IsAbs(socketPath) {
		return errors.New("control socket path must be absolute")
	}
	directory := filepath.Dir(filepath.Clean(socketPath))
	if info, err := os.Lstat(directory); err == nil {
		if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
			return errors.New("control socket directory is not a real directory")
		}
	} else if !os.IsNotExist(err) {
		return err
	} else if err := os.MkdirAll(directory, 0o755); err != nil {
		return fmt.Errorf("create control socket directory: %w", err)
	}
	if err := os.Chown(directory, 0, 0); err != nil {
		return fmt.Errorf("set control socket directory owner: %w", err)
	}
	if err := os.Chmod(directory, 0o755); err != nil {
		return fmt.Errorf("set control socket directory mode: %w", err)
	}
	if info, err := os.Lstat(socketPath); err == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return errors.New("refusing to replace non-socket control path")
		}
		if err := os.Remove(socketPath); err != nil {
			return fmt.Errorf("remove stale control socket: %w", err)
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	return nil
}

func writeControlConfiguration(path string, content []byte, adminGID int) error {
	directory := filepath.Dir(path)
	if err := os.MkdirAll(directory, 0o750); err != nil {
		return fmt.Errorf("create configuration directory: %w", err)
	}
	info, err := os.Lstat(directory)
	if err != nil {
		return fmt.Errorf("inspect configuration directory: %w", err)
	}
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return errors.New("configuration directory is not a real directory")
	}
	temporary, err := os.CreateTemp(directory, ".steer-config-*")
	if err != nil {
		return fmt.Errorf("create temporary configuration: %w", err)
	}
	temporaryPath := temporary.Name()
	defer os.Remove(temporaryPath)
	closeWithError := func(err error) error {
		_ = temporary.Close()
		return err
	}
	if err := temporary.Chmod(0o640); err != nil {
		return closeWithError(err)
	}
	if err := temporary.Chown(0, adminGID); err != nil {
		return closeWithError(err)
	}
	if _, err := temporary.Write(content); err != nil {
		return closeWithError(err)
	}
	if err := temporary.Sync(); err != nil {
		return closeWithError(err)
	}
	if err := temporary.Close(); err != nil {
		return err
	}
	if err := os.Rename(temporaryPath, path); err != nil {
		return fmt.Errorf("replace canonical configuration: %w", err)
	}
	return nil
}

func readLimitedFile(path string, limit int64) ([]byte, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, errors.New("file exceeds size limit")
	}
	return data, nil
}

func decodeStrictJSON(data []byte, target any) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(target); err != nil {
		return err
	}
	var trailing any
	if err := decoder.Decode(&trailing); err != io.EOF {
		if err == nil {
			return errors.New("multiple JSON values")
		}
		return err
	}
	return nil
}

// This separate launchd job remains available if the runtime is killed.
func watchDNSRecovery(ctx context.Context, options macosplatform.BackendOptions) {
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for {
		operationCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
		backend := macosplatform.NewBackend(macosplatform.ExecRunner{}, model.Intent{}, options)
		if err := backend.RecoverDNSIfStopped(operationCtx); err != nil {
			fmt.Fprintln(os.Stderr, "DNS recovery:", err)
		}
		cancel()
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}
