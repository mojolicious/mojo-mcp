use Mojo::Base -strict, -signatures;

use Test::More;
use MCP::Tool;
use Mojo::JSON qw(false true);

subtest 'Default input schema' => sub {
  my $tool = MCP::Tool->new;

  is $tool->validate_input({}),    0, 'empty object is valid';
  is $tool->validate_input(undef), 1, 'undefined arguments are invalid';
};

subtest 'Required properties' => sub {
  my $tool = MCP::Tool->new(
    input_schema => {type => 'object', properties => {msg => {type => 'string'}}, required => ['msg']});

  is $tool->validate_input({msg => 'hello'}), 0, 'required string is valid';
  is $tool->validate_input({}),               1, 'missing required property is invalid';
  is $tool->validate_input({msg => 23}),      1, 'wrong property type is invalid';
};

subtest 'Additional properties' => sub {
  my $tool = MCP::Tool->new(
    input_schema => {type => 'object', properties => {msg => {type => 'string'}}, additionalProperties => false});

  is $tool->validate_input({msg => 'hello'}),             0, 'known property is valid';
  is $tool->validate_input({msg => 'hello', extra => 1}), 1, 'unknown property is invalid';
};

subtest 'Default dialect is JSON Schema 2020-12' => sub {
  my $tool
    = MCP::Tool->new(
    input_schema => {type => 'object', properties => {pair => {type => 'array', prefixItems => [{type => 'integer'}]}}}
    );

  is $tool->validate_input({pair => [23, 'whatever']}), 0, 'prefixItems satisfied';
  is $tool->validate_input({pair => ['nope']}),         1, 'prefixItems violated';

  my $dependent = MCP::Tool->new(input_schema => {type => 'object', dependentRequired => {a => ['b']}});
  is $dependent->validate_input({a => 1, b => 2}), 0, 'dependentRequired satisfied';
  is $dependent->validate_input({a => 1}),         1, 'dependentRequired violated';
};

subtest 'Explicit dialect' => sub {
  my $tool = MCP::Tool->new(
    input_schema => {
      '$schema'  => 'http://json-schema.org/draft-07/schema#',
      type       => 'object',
      properties => {pair => {type => 'array', prefixItems => [{type => 'integer'}]}}
    }
  );

  is $tool->validate_input({pair => ['nope']}), 0, 'prefixItems is not a draft-07 keyword';
};

subtest 'Unsupported dialect' => sub {
  my $tool = MCP::Tool->new(input_schema => {'$schema' => 'https://json-schema.org/draft/2077-01/schema'});

  eval { $tool->validate_input({}) };
  like $@, qr/Unsupported JSON Schema dialect/, 'unsupported dialect';
};

subtest 'References' => sub {
  my $local = MCP::Tool->new(input_schema =>
      {type => 'object', properties => {msg => {'$ref' => '#/$defs/text'}}, '$defs' => {text => {type => 'string'}}});
  is $local->validate_input({msg => 'hello'}), 0, 'local reference resolved';
  is $local->validate_input({msg => 23}),      1, 'local reference enforced';

  my $remote = MCP::Tool->new(
    input_schema => {type => 'object', properties => {msg => {'$ref' => 'https://example.com/schema.json'}}});
  is $remote->validate_input({msg => 'hello'}), 1, 'network reference is not dereferenced';
};

subtest 'Composition depth' => sub {
  my $tool = MCP::Tool->new(
    max_schema_depth => 3,
    input_schema     => {allOf => [{allOf => [{allOf => [{allOf => [{type => 'object'}]}]}]}]}
  );

  is $tool->validate_input({}), 1, 'schema nested too deeply';
};

subtest 'Header annotations' => sub {
  my $string  = {type => 'string', 'x-mcp-header' => 'Foo'};
  my $invalid = sub ($properties, %schema) {
    MCP::Tool->new(input_schema => {type => 'object', properties => $properties, %schema})->validate_header_params;
  };

  is $invalid->({}), 0, 'no annotations';
  is $invalid->({a              => $string, b => {type => 'integer', 'x-mcp-header' => 'Bar'}}), 0, 'different names';
  is $invalid->({a              => {type => ['boolean', 'null'], 'x-mcp-header' => 'Foo'}}),     0, 'nullable type';
  is $invalid->({a              => {type => 'object', properties => {b => $string}}}),           0, 'nested property';
  is $invalid->({'x-mcp-header' => {type => 'string'}}), 0, 'property with the same name';

  is $invalid->({a => $string, b => {type => 'string', 'x-mcp-header' => 'foo'}}), 1, 'same name in different case';
  is $invalid->({a => {type => 'string', 'x-mcp-header' => ''}}),     1, 'empty name';
  is $invalid->({a => {type => 'string', 'x-mcp-header' => "a\nb"}}), 1, 'invalid name';
  is $invalid->({a => {type => 'number', 'x-mcp-header' => 'Foo'}}),  1, 'number is not allowed';
  is $invalid->({a => {type => ['string', 'number'], 'x-mcp-header' => 'Foo'}}), 1, 'more than one type';
  is $invalid->({a => {type => 'array', items => $string}}), 1, 'array item';
  is $invalid->({}, anyOf => [{properties => {a => $string}}]), 1, 'composition keyword';
};

subtest 'Output validation' => sub {
  my $tool = MCP::Tool->new(
    output_schema => {type => 'object', properties => {count => {type => 'integer'}}, required => ['count']});

  is $tool->validate_output({count => 23}),  0, 'structured content is valid';
  is $tool->validate_output({count => 'x'}), 1, 'structured content is invalid';

  my $result = $tool->structured_result({count => 23});
  is $result->{isError}, false, 'not an error';
  is_deeply $result->{structuredContent}, {count => 23}, 'structured content';

  my $invalid = $tool->structured_result({count => 'x'});
  is $invalid->{isError},           true,                                                  'is an error';
  is $invalid->{structuredContent}, undef,                                                 'no structured content';
  is $invalid->{content}[0]{text},  'Structured content does not match the output schema', 'error message';

  my $error = $tool->structured_result({reason => 'whatever'}, 1);
  is $error->{isError}, true, 'is an error';
  is_deeply $error->{structuredContent}, {reason => 'whatever'}, 'output schema does not apply to errors';

  my $schemaless = MCP::Tool->new;
  is $schemaless->validate_output({whatever => 1}), 0, 'no output schema';
};

subtest 'Results' => sub {
  my $tool = MCP::Tool->new;
  is_deeply $tool->text_result(5), {content => [{type => 'text', text => '5'}], isError => false}, 'text';
  is_deeply $tool->audio_result('x', {mime_type => 'audio/ogg'}, 1),
    {content => [{type => 'audio', data => 'eA==', mimeType => 'audio/ogg'}], isError => true}, 'audio';

  my $annotations = {audience => ['user']};
  is_deeply $tool->image_result('x', {annotations => $annotations, mime_type => 'image/gif'}),
    {
    content => [{type => 'image', data => 'eA==', mimeType => 'image/gif', annotations => $annotations}],
    isError => false
    },
    'image';

  my $options = {annotations => $annotations, description => 'Foo', mime_type => 'text/html', name => 'foo'};
  my $link    = {type => 'resource_link', uri => 'file:///a', name => 'foo', description => 'Foo'};
  is_deeply $tool->resource_link_result('file:///a', $options),
    {content => [{%$link, annotations => $annotations, mimeType => 'text/html'}], isError => false}, 'resource link';
};

done_testing;
