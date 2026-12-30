package MCP::Client;
use Mojo::Base 'MCP::Implementation', -signatures;

use Carp       qw(carp croak);
use List::Util qw(any first min);
use MCP::Client::Exception;
use MCP::Client::Transport::HTTP;
use MCP::Client::Transport::Memory;
use MCP::Client::Transport::Stdio;
use MCP::Constants qw(HEADER_MISMATCH META_CLIENT_CAPABILITIES META_CLIENT_INFO META_PROTOCOL_VERSION),
  qw(PROTOCOL_VERSION SUPPORTED_VERSIONS UNSUPPORTED_PROTOCOL_VERSION);
use MCP::Tool;
use Mojo::IOLoop;
use Mojo::Promise;
use Mojo::Util   qw(monkey_patch);
use Scalar::Util qw(blessed);

use constant {MAX_PAGES => 1000, MAX_ROUNDS => 10};

has capabilities => sub { {} };
has 'elicitation';
has name             => 'PerlClient';
has protocol_version => PROTOCOL_VERSION;
has request_timeout  => 60;
has 'transport';

# Blocking variants of all the methods returning a promise
for my $name (
  qw(call_tool complete discover get_prompt get_skill list_prompts list_resource_templates list_resources list_skills),
  qw(list_tools listen read_directory read_resource send_request)
  )
{
  monkey_patch __PACKAGE__, $name, sub ($self, @args) { return $self->_wait("${name}_p", @args) };
}

sub new ($class, @args) {
  my $self    = $class->SUPER::new(@args);
  my %options = map { exists $self->{$_} ? ($_ => delete $self->{$_}) : () } qw(command headers server ua url);
  return $self if $self->transport;

  my $type = $options{command} ? 'Stdio' : $options{server} ? 'Memory' : 'HTTP';
  return $self->transport("MCP::Client::Transport::$type"->new(%options));
}

sub build_notification ($self, $method, $params = {}) {
  return {jsonrpc => '2.0', method => $method, params => $params};
}

sub build_request ($self, $method, $params = {}) {
  my $meta = {%{$params->{_meta} // {}}};
  $meta->{+META_CLIENT_CAPABILITIES} = $self->_capabilities;
  $meta->{+META_CLIENT_INFO}         = $self->implementation;
  $meta->{+META_PROTOCOL_VERSION}    = $self->protocol_version;
  my $request = $self->build_notification($method, {%$params, _meta => $meta});
  $request->{id} = $self->{id} = $self->{id} ? $self->{id} + 1 : 1;
  return $request;
}

sub call_tool_p ($self, $name, $args = {}, $options = {}) {
  return $self->_call_p('tools/call', {name => $name, arguments => $args}, $options)->then(sub ($result) {
    $self->_check_output($name, $result);
  });
}

sub complete_p ($self, $ref, $name, $value, $args = {}) {
  my $params = {ref => $ref, argument => {name => $name, value => $value}, context => {arguments => $args}};
  return $self->_request_p('completion/complete', $params);
}

sub discover_p ($self) { return $self->_request_p('server/discover') }

sub get_prompt_p ($self, $name, $args = {}, $options = {}) {
  return $self->_call_p('prompts/get', {name => $name, arguments => $args}, $options);
}

sub get_skill_p ($self, $uri) { return $self->_request_p('skills/get', {uri => $uri}) }

sub list_prompts_p ($self) { return $self->_list_p('prompts/list', 'prompts') }

sub list_resource_templates_p ($self) { return $self->_list_p('resources/templates/list', 'resourceTemplates') }

sub list_resources_p ($self) { return $self->_list_p('resources/list', 'resources') }

sub list_skills_p ($self) { return $self->_list_p('skills/list', 'skills') }

sub list_tools_p ($self) {
  return $self->_list_p('tools/list', 'tools')->then(sub ($result) {
    $self->_remember_tools($result);
  });
}

sub listen_p ($self, $filter, $cb) {
  my $request = $self->build_request('subscriptions/listen', {notifications => $filter});
  return $self->_send_p($request, $cb, 0)->then(sub ($response) {
    _result($response) if $response;
    return 1;
  });
}

sub read_directory_p ($self, $uri) {
  return $self->_list_p('resources/directory/read', 'resources', {uri => $uri});
}

sub read_resource_p ($self, $uri, $options = {}) {
  return $self->_call_p('resources/read', {uri => $uri}, $options);
}

sub send_request_p ($self, $request) {
  return $self->_send_p(
    $request,
    sub ($message) {
      $self->emit(notification => $message);
      return 1;
    },
    $self->request_timeout
  );
}

# Requests are answered one after another, there might be a human on the other end
sub _answer_p ($self, $requests) {
  my %responses;
  my $promise = Mojo::Promise->resolve;
  for my $name (sort keys %$requests) {
    $promise = $promise->then(sub { $self->elicitation->($self, $requests->{$name}{params}) })
      ->then(sub ($response = undef) { $responses{$name} = $response });
  }
  return $promise->then(sub { \%responses });
}

sub _call_p ($self, $method, $params, $options, $round = 0) {
  my $retry = {};
  $retry->{inputResponses} = $options->{input_responses} if $options->{input_responses};
  $retry->{requestState}   = $options->{request_state}   if defined $options->{request_state};
  my $request = $self->build_request($method, {%$params, %$retry});

  my $progress = $options->{progress};
  my $token    = $request->{id};
  $request->{params}{_meta}{progressToken} = $token if $progress;
  my $cb = sub ($message) {
    $self->emit(notification => $message);
    return 1 unless $progress && $message->{method} eq 'notifications/progress';
    my $params = $message->{params};
    $progress->(@$params{qw(progress total message)}) if ($params->{progressToken} // '') eq $token;
    return 1;
  };

  my $timeout = $options->{timeout} // $self->request_timeout;
  return $self->_send_p($request, $cb, $timeout)->then(sub ($response) {
    my $result = _result($response);
    return $result unless $self->_can_answer($result);
    die MCP::Client::Exception->new("More than @{[MAX_ROUNDS]} rounds of input requests") if $round == MAX_ROUNDS;

    my $requests = $result->{inputRequests};
    my $next     = {progress => $progress, request_state => $result->{requestState}, timeout => $timeout};
    return $self->_call_p($method, $params, $next, $round + 1) unless $requests;
    return $self->_answer_p($requests)->then(sub ($responses) {
      return $self->_call_p($method, $params, {%$next, input_responses => $responses}, $round + 1);
    });
  });
}

sub _can_answer ($self, $result) {
  return 0 unless $self->elicitation && ($result->{resultType} // '') eq 'input_required';
  return !any { $_->{method} ne 'elicitation/create' } values %{$result->{inputRequests} // {}};
}

sub _capabilities ($self) {
  my $capabilities = $self->capabilities;
  return $capabilities if !$self->elicitation || $capabilities->{elicitation};
  return {%$capabilities, elicitation => {}};
}

sub _check_output ($self, $name, $result) {
  return $result unless (my $tool = $self->{tools}{$name}) && ($result->{resultType} // 'complete') eq 'complete';
  return $result if $result->{isError} || !$tool->output_schema;
  return $result if exists $result->{structuredContent} && $tool->validate_output($result->{structuredContent});
  die MCP::Client::Exception->new(qq{Structured content of tool "$name" does not match the output schema});
}

sub _error_code ($response) {
  return 0 unless ref $response eq 'HASH' && ref(my $error = $response->{error}) eq 'HASH';
  return $error->{code} // 0;
}

sub _list_p ($self, $method, $field, $params = {}, $pages = []) {
  return $self->_request_p($method, $params)->then(sub ($page) {
    push @$pages, $page;

    # Any cursor that is defined has to be followed, even an empty string
    if (defined(my $cursor = $page->{nextCursor})) {
      die MCP::Client::Exception->new("More than @{[MAX_PAGES]} pages") if @$pages == MAX_PAGES;
      return $self->_list_p($method, $field, {%$params, cursor => $cursor}, $pages);
    }

    my $result = {%{$pages->[0]}, $field => [map { @{$_->{$field} // []} } @$pages]};
    delete $result->{nextCursor};
    $result->{ttlMs} = min(map { $_->{ttlMs} // 0 } @$pages) if @$pages > 1;
    return $result;
  });
}

sub _remember_tools ($self, $result) {
  my @tools;
  $self->{tools} = {};
  for my $info (@{$result->{tools}}) {
    my $tool = MCP::Tool->new(
      name          => $info->{name},
      input_schema  => $info->{inputSchema},
      output_schema => $info->{outputSchema}
    );
    unless ($tool->validate_header_params) {
      carp qq{Ignoring tool "$info->{name}" with invalid x-mcp-header annotations};
      next;
    }
    $self->{tools}{$info->{name}} = $tool;
    push @tools, $info;
  }

  return {%$result, tools => \@tools};
}

sub _renegotiate ($response) {
  return undef unless _error_code($response) == UNSUPPORTED_PROTOCOL_VERSION;
  my %supported = map { $_ => 1 } @{($response->{error}{data} // {})->{supported} // []};
  return first { $supported{$_} } @{(SUPPORTED_VERSIONS)};
}

sub _request_p ($self, @args) { return $self->send_request_p($self->build_request(@args))->then(\&_result) }

sub _result ($response) {
  die MCP::Client::Exception->new('No response') unless ref $response eq 'HASH';
  if (my $err = $response->{error}) {
    die MCP::Client::Exception->new($err->{message})->code($err->{code})->data($err->{data});
  }
  return $response->{result};
}

sub _send_p ($self, $request, $cb, $timeout) {
  return $self->_transport_p($request, $cb, $timeout)->then(sub ($response) {

    # The input schema might be unknown or have changed, so refresh it and try once more
    if ($request->{method} eq 'tools/call' && _error_code($response) == HEADER_MISMATCH) {
      return $self->list_tools_p->then(sub { $self->_transport_p($request, $cb, $timeout) }, sub {$response});
    }

    return $response unless my $version = _renegotiate($response);
    return $response if $version eq $self->protocol_version;

    $self->protocol_version($version);
    $request->{params}{_meta}{+META_PROTOCOL_VERSION} = $version;
    return $self->_transport_p($request, $cb, $timeout);
  });
}

sub _transport_p ($self, $request, $cb, $timeout) {
  my $transport = $self->transport;
  my $id        = $request->{id};
  my $tool      = $request->{method} eq 'tools/call' ? $self->{tools}{$request->{params}{name} // ''} : undef;

  my $promise = Mojo::Promise->new;
  my $abort   = sub ($err) {
    $promise->reject($err);
    $transport->cancel($id) if defined $id;
  };
  my $timer
    = $timeout
    ? Mojo::IOLoop->timer($timeout => sub { $abort->(MCP::Client::Exception->new('Request timeout')) })
    : undef;

  # Exceptions would otherwise end up in the transport
  my $safe = sub ($message) {
    my $continue;
    return $abort->($@)     unless eval { $continue = $cb->($message); 1 };
    $transport->cancel($id) unless $continue;
  };
  $promise->resolve($transport->send_p($request, $safe, {tool => $tool}));
  return $promise->finally(sub { Mojo::IOLoop->remove($timer) if $timer });
}

sub _wait ($self, $method, @args) {
  croak qq{Blocking calls are not possible inside a running event loop, use "$method" instead}
    if Mojo::IOLoop->is_running;

  my ($result, $err);
  $self->$method(@args)->then(sub ($value) { $result = $value }, sub ($reason) { $err = $reason })->wait;
  return $result unless defined $err;
  die blessed $err && $err->isa('MCP::Client::Exception') ? $err->trace(2) : $err;
}

1;

=encoding utf8

=head1 NAME

MCP::Client - MCP client

=head1 SYNOPSIS

  use MCP::Client;

  # Blocking
  my $client = MCP::Client->new(url => 'http://localhost:3000/mcp');
  my $tools  = $client->list_tools;
  my $result = $client->call_tool('echo', {msg => 'Hello!'});
  say $result->{content}[0]{text};

  # Non-blocking
  $client->call_tool_p('echo', {msg => 'Hello!'})->then(sub ($result) {
    say $result->{content}[0]{text};
  })->catch(sub ($err) {
    warn "Something went wrong: $err";
  })->wait;

  # Without a web server
  my $client = MCP::Client->new(server => MCP::Server->new);
  my $client = MCP::Client->new(command => ['perl', 'server.pl']);

=head1 DESCRIPTION

L<MCP::Client> is a client for MCP (Model Context Protocol), primarily meant for testing. It can talk to servers over
HTTP, start them as a subprocess, or use a L<MCP::Server> object in the same process.

It is exactly conformant on the wire, sending the C<_meta> fields and routing headers every request has to carry.
Caching and the OAuth authorization flow are left to the application, so a test always sees what the server really
does.

Every method that makes a request has a non-blocking variant with the suffix C<_p>. The blocking ones run the event loop
until the request is done, so they throw an exception if it is already running. Failed requests are reported with
L<MCP::Client::Exception> objects.

=head1 EVENTS

L<MCP::Client> inherits all events from L<MCP::Implementation> and emits the following new ones.

=head2 notification

  $client->on(notification => sub ($client, $notification) { ... });

Emitted for every JSON-RPC notification the server sends on the response stream of a request, such as a progress
report for a long running tool call.

=head1 ATTRIBUTES

L<MCP::Client> inherits all attributes from L<MCP::Implementation> and implements the following new ones.

=head2 capabilities

  my $capabilities = $client->capabilities;
  $client          = $client->capabilities({elicitation => {}});

Capabilities to declare with every request, defaults to an empty hash reference. The C<elicitation> capability is added
automatically if there is an L</"elicitation"> callback.

=head2 elicitation

  my $cb  = $client->elicitation;
  $client = $client->elicitation(sub ($client, $params) {...});

Callback to answer questions of the server, defaults to C<undef>. It receives the parameters of an
C<elicitation/create> request, and returns the result, or a L<Mojo::Promise> object that resolves with it. The original
request is then repeated, for up to C<10> rounds.

  $client->elicitation(sub ($client, $params) {
    say $params->{message};
    return {action => 'accept', content => {ok => \1}};
  });

Only forms are supported by default, set the C<elicitation> capability yourself for other modes. Without a callback, or
if the server also asks for something else, C<input_required> results are returned to the caller.

=head2 name

  my $name = $client->name;
  $client  = $client->name('PerlClient');

The name of the client, defaults to C<PerlClient>.

=head2 protocol_version

  my $version = $client->protocol_version;
  $client     = $client->protocol_version('2026-07-28');

The protocol version to make requests with, defaults to L<MCP::Constants/"PROTOCOL_VERSION">. A server rejecting it
with an C<UnsupportedProtocolVersionError> gets one more chance with the newest version both sides support, and that
version is remembered for subsequent requests.

=head2 request_timeout

  my $timeout = $client->request_timeout;
  $client     = $client->request_timeout(5);

How long to wait for a response in seconds, defaults to C<60>. After that the request is cancelled, and an exception is
thrown. Progress reports do not extend the time. Setting the value to C<0> allows requests to wait indefinitely.
Requests that are repeated, such as after L</"elicitation">, start over, and L</"listen"> has no timeout.

=head2 transport

  my $transport = $client->transport;
  $client       = $client->transport(MCP::Client::Transport::HTTP->new);

The L<MCP::Client::Transport> object used to send requests, usually chosen by L</"new">.

=head1 METHODS

L<MCP::Client> inherits all methods from L<MCP::Implementation> and implements the following new ones.

Lists the server splits into pages are always returned as a whole. An exception is thrown if there are more than
C<1000> pages.

=head2 build_notification

  my $notification = $client->build_notification('method_name', {param1 => 'value1'});

Builds a JSON-RPC notification with the given method name and parameters.

=head2 build_request

  my $request = $client->build_request('method_name', {param1 => 'value1'});

Builds a JSON-RPC request with the given method name and parameters, adding the C<_meta> fields every request has to
carry.

=head2 call_tool

  my $result = $client->call_tool('tool_name');
  my $result = $client->call_tool('tool_name', {arg1 => 'value1'});
  my $result = $client->call_tool('tool_name', {arg1 => 'value1'}, {request_state => $state});

Calls a tool on the MCP server with the specified name and arguments, returning the result.

Arguments the tool wants mirrored with C<x-mcp-header> are sent as C<Mcp-Param-*> headers. The input schema is known
from L</"list_tools">, which is called automatically if the server reports a header mismatch.

If the output schema of the tool is known from L</"list_tools">, an exception is thrown for structured content that does
not match it. Use L</"send_request"> to receive everything unchecked.

A result with C<resultType> set to C<input_required> is returned as-is, unless it can be answered with
L</"elicitation">.

These options are currently available:

=over 2

=item input_responses

  input_responses => {confirm => {action => 'accept', content => {ok => \1}}}

Responses to the input requests of an earlier C<input_required> result, keyed by the same names.

=item progress

  progress => sub ($progress, $total, $message) {...}

Request progress reports for this call, and invoke the callback for every one of them. The arguments are the same as for
L<MCP::Server::Context/"notify_progress">.

=item request_state

  request_state => 'eyJ...'

The C<requestState> of an earlier C<input_required> result, passed back verbatim.

=item timeout

  timeout => 300

Use this value instead of L</"request_timeout"> for this call.

=back

=head2 call_tool_p

  my $promise = $client->call_tool_p('tool_name', {arg1 => 'value1'});

Same as L</"call_tool">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 complete

  my $result = $client->complete({type => 'ref/prompt', name => 'prompt_name'}, 'arg1', 'val');
  my $result = $client->complete({type => 'ref/resource', uri => 'user://{name}'}, 'name', 's');
  my $result = $client->complete({type => 'ref/prompt', name => 'prompt_name'}, 'arg2', 'val', {arg1 => 'value1'});

Get suggestions for an argument of a prompt or resource template from the MCP server, based on what has been typed so
far, and optionally the values of other arguments.

=head2 complete_p

  my $promise = $client->complete_p({type => 'ref/prompt', name => 'prompt_name'}, 'arg1', 'val');

Same as L</"complete">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 discover

  my $result = $client->discover;

Discover the protocol versions, capabilities, and instructions of the MCP server.

=head2 discover_p

  my $promise = $client->discover_p;

Same as L</"discover">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 get_prompt

  my $result = $client->get_prompt('prompt_name');
  my $result = $client->get_prompt('prompt_name', {arg1 => 'value1'});
  my $result = $client->get_prompt('prompt_name', {arg1 => 'value1'}, {request_state => $state});

Get a prompt from the MCP server with the specified name and arguments, returning the result. Takes the same options
as L</"call_tool">.

=head2 get_prompt_p

  my $promise = $client->get_prompt_p('prompt_name', {arg1 => 'value1'});

Same as L</"get_prompt">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 get_skill

  my $result = $client->get_skill('skill://code-review/SKILL.md');

Get the description of a skill from the MCP server. The files of the skill are available with L</"read_resource">. Note
that this method is B<EXPERIMENTAL> and might change without warning!

=head2 get_skill_p

  my $promise = $client->get_skill_p('skill://code-review/SKILL.md');

Same as L</"get_skill">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 list_prompts

  my $prompts = $client->list_prompts;

Lists all available prompts on the MCP server.

=head2 list_prompts_p

  my $promise = $client->list_prompts_p;

Same as L</"list_prompts">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 list_resource_templates

  my $templates = $client->list_resource_templates;

Lists all available resource templates on the MCP server.

=head2 list_resource_templates_p

  my $promise = $client->list_resource_templates_p;

Same as L</"list_resource_templates">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 list_resources

  my $resources = $client->list_resources;

Lists all available resources on the MCP server.

=head2 list_resources_p

  my $promise = $client->list_resources_p;

Same as L</"list_resources">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 list_skills

  my $skills = $client->list_skills;

Lists all available skills on the MCP server. Note that this method is B<EXPERIMENTAL> and might change without warning!

=head2 list_skills_p

  my $promise = $client->list_skills_p;

Same as L</"list_skills">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 list_tools

  my $tools = $client->list_tools;

Lists all available tools on the MCP server. Tools with invalid C<x-mcp-header> annotations are left out with a
warning, as the protocol requires.

=head2 list_tools_p

  my $promise = $client->list_tools_p;

Same as L</"list_tools">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 listen

  my $bool = $client->listen({toolsListChanged => \1}, sub ($message) {...});

Open a C<subscriptions/listen> stream for the requested notification types, invoking the callback for every message the
server sends, starting with the acknowledgement. Returning a false value from the callback closes the stream. Over HTTP
only servers configured with C<< streaming => 1 >> support this, throws an exception if the request fails.

=head2 listen_p

  my $promise = $client->listen_p({toolsListChanged => \1}, sub ($message) {...});

Same as L</"listen">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 new

  my $client = MCP::Client->new;
  my $client = MCP::Client->new(url => 'http://localhost:3000/mcp', headers => {Authorization => 'Bearer abc123'});
  my $client = MCP::Client->new(command => ['perl', 'server.pl']);
  my $client = MCP::Client->new(server => MCP::Server->new);

Construct a new L<MCP::Client> object, and choose the L</"transport">. That is L<MCP::Client::Transport::Stdio> for
C<command>, L<MCP::Client::Transport::Memory> for C<server>, and L<MCP::Client::Transport::HTTP> for everything else,
which accepts C<headers>, C<ua>, and C<url>.

=head2 read_directory

  my $result = $client->read_directory('skill://code-review');

Lists the files and directories directly below a directory on the MCP server, which are described like the results of
L</"list_resources">. Directories have the MIME type C<inode/directory>. Only available if the server has declared
C<directoryRead> for the Skills extension. Note that this method is B<EXPERIMENTAL> and might change without warning!

=head2 read_directory_p

  my $promise = $client->read_directory_p('skill://code-review');

Same as L</"read_directory">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 read_resource

  my $result = $client->read_resource('file:///path/to/resource.txt');
  my $result = $client->read_resource('file:///path/to/resource.txt', {request_state => $state});

Reads a resource from the MCP server with the specified URI, returning the result. Takes the same options as
L</"call_tool">.

=head2 read_resource_p

  my $promise = $client->read_resource_p('file:///path/to/resource.txt');

Same as L</"read_resource">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head2 send_request

  my $response = $client->send_request($request);

Sends a JSON-RPC request to the MCP server and returns the response, or C<undef> if the server accepted it without
one. Error responses are returned too, exceptions are only thrown if there is no response.

=head2 send_request_p

  my $promise = $client->send_request_p($request);

Same as L</"send_request">, but performs the request non-blocking and returns a L<Mojo::Promise> object.

=head1 SEE ALSO

L<MCP>, L<https://mojolicious.org>, L<https://modelcontextprotocol.io>.

=cut
