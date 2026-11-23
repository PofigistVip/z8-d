module z8.emitter;

import std.algorithm : canFind, sort;
import std.algorithm.mutation : SwapStrategy;
import std.array : join;
import std.conv : to;
import std.format : format;
import std.string : replace, startsWith, endsWith, split;
import z8.compiler_model;
import z8.lexer : TokenKind, decodeStringLiteral;
import z8.d_writer : formatDSource;
import z8.native_enum_order : enumSortOrder, enumJoinNames;

private string operatorDName(string symbol) {
    switch (symbol) {
        case "!": return "z8op_not"; case "~": return "z8op_complement";
        case "+": return "z8op_add"; case "-": return "z8op_negate";
        case "*": return "z8op_multiply"; case "/": return "z8op_divide"; case "%": return "z8op_modulo";
        case "==": return "z8op_equal"; case "!=": return "z8op_not_equal";
        case "<": return "z8op_less"; case ">": return "z8op_greater";
        case "<=": return "z8op_less_equal"; case ">=": return "z8op_greater_equal";
        case "&": return "z8op_bit_and"; case "|": return "z8op_bit_or"; case "^": return "z8op_bit_xor";
        case "&&": return "z8op_and"; case "||": return "z8op_or";
        case "=": return "z8op_assign";
        default: assert(0, "unsupported operator");
    }
}
private string methodDName(Method method) {
    if (method.isCastOperator)
        return "z8cast_" ~ ([ValueType.selfType, ValueType.enumType].canFind(method.returnType) ? method.returnObjectClass.emittedName : method.name.text[13 .. $]);
    return method.operatorSymbol.length ? operatorDName(method.operatorSymbol) : "m_" ~ method.name.text;
}

private string dType(ValueType type, Program objectClass = null, Program[] keyObjectClasses = null) {
    if (isDynamicArray(type)) return "Z8ValueArray!(" ~ dType(elementType(type), objectClass, keyObjectClasses) ~ ")";
    if (isSqlArray(type)) return "Z8Array!(" ~ dType(elementType(type)) ~ ")";
    if (isMap(type)) {
        auto key = mapKeyType(type), value = mapValueType(type);
        if (value == ValueType.stringType && key == ValueType.stringType) return "Z8StringMap";
        if (value == ValueType.primaryType && key == ValueType.stringType) return "Z8PrimaryMap";
        if (value == ValueType.intType && key == ValueType.stringType) return "Z8StringIntMap";
        auto innerKeys = innerMapKeyClasses(type, keyObjectClasses);
        auto keyType = dType(key, outerMapKeyClass(type, keyObjectClasses));
        auto valueType = dType(value, objectClass, innerKeys);
        bool keyObject = key == ValueType.selfType, valueObject = hasCovariantObjects(value);
        auto storedKey = keyObject ? "Z8Object" : keyType;
        auto storedValue = valueObject ? "Object" : valueType;
        string storage;
        if (key == ValueType.selfType)
            storage = "Z8ReferenceKeyMap!(" ~ storedKey ~ ", " ~ storedValue ~ ")";
        else if ([ValueType.enumType, ValueType.exceptionType, ValueType.encodingType, ValueType.ftsQueryType, ValueType.ftsType].canFind(key) || isSqlType(key))
            storage = "Z8ObjectKeyMap!(" ~ storedKey ~ ", " ~ storedValue ~ ")";
        else if ([ValueType.dateType, ValueType.datespanType, ValueType.binaryType, ValueType.geometryType, ValueType.fileType].canFind(key))
            storage = "Z8ReferenceKeyMap!(" ~ storedKey ~ ", " ~ storedValue ~ ")";
        else {
            auto templateName = key == ValueType.primaryType ? "Z8PrimaryKeyMap" :
                key == ValueType.stringType ? "Z8StringValueMap" :
                key == ValueType.intType ? "Z8IntMap" : key == ValueType.boolType ? "Z8BoolMap" :
                key == ValueType.decimalType ? "Z8DecimalMap" : "Z8GuidMap";
            storage = templateName ~ "!(" ~ storedValue ~ ")";
        }
        if (keyObject || valueObject)
            return "Z8CovariantMap!(" ~ keyType ~ ", " ~ valueType ~ ", " ~ storage ~ ", " ~
                (keyObject ? "true" : "false") ~ ", " ~ (valueObject ? "true" : "false") ~ ")";
        return storage;
    }
    switch (type) {
        case ValueType.intType: return "long"; case ValueType.boolType: return "bool";
        case ValueType.decimalType: return "Z8Decimal";
        case ValueType.voidType: return "void"; case ValueType.stringType: return "wstring";
        case ValueType.exceptionType: return "Throwable";
        case ValueType.encodingType: return "Z8Encoding";
        case ValueType.sqlBoolType: return "Z8SqlBool";
        case ValueType.sqlIntType: return "Z8SqlInt";
        case ValueType.sqlDecimalType: return "Z8SqlDecimal";
        case ValueType.sqlStringType: return "Z8SqlString";
        case ValueType.sqlGuidType: return "Z8SqlGuid";
        case ValueType.sqlDateType: return "Z8SqlDate";
        case ValueType.sqlDatespanType: return "Z8SqlDatespan";
        case ValueType.sqlBinaryType: return "Z8SqlBinary";
        case ValueType.sqlGeometryType: return "Z8SqlGeometry";
        case ValueType.sqlPrimaryType: return "Z8SqlPrimary";
        case ValueType.ftsType: return "Z8Fts";
        case ValueType.ftsQueryType: return "Z8FtsQueryType";
        case ValueType.guidType: return "Z8Guid";
        case ValueType.binaryType: return "Z8Binary";
        case ValueType.datespanType: return "Z8Datespan";
        case ValueType.dateType: return "Z8Date";
        case ValueType.geometryType: return "Z8Geometry";
        case ValueType.fileType: return "Z8File";
        case ValueType.primaryType: return "Z8Primary";
        case ValueType.selfType: assert(objectClass !is null); return objectClass.emittedName;
        case ValueType.selfArray: assert(objectClass !is null); return "Z8ObjectArray!(" ~ objectClass.emittedName ~ ")";
        case ValueType.selfMatrix: assert(objectClass !is null); return "Z8NestedObjectArray!(Z8ObjectArray!(" ~ objectClass.emittedName ~ "))";
        case ValueType.intArray: return "Z8Array!long";
        case ValueType.intMatrix: return "Z8Array!(Z8Array!long)";
        case ValueType.decimalArray: return "Z8Array!Z8Decimal";
        case ValueType.decimalMatrix: return "Z8Array!(Z8Array!Z8Decimal)";
        case ValueType.boolArray: return "Z8Array!bool";
        case ValueType.boolMatrix: return "Z8Array!(Z8Array!bool)";
        case ValueType.stringArray: return "Z8Array!wstring";
        case ValueType.stringMatrix: return "Z8Array!(Z8Array!wstring)";
        case ValueType.primaryArray: return "Z8Array!Z8Primary";
        case ValueType.primaryMatrix: return "Z8Array!(Z8Array!Z8Primary)";
        case ValueType.guidArray: return "Z8Array!Z8Guid";
        case ValueType.guidMatrix: return "Z8Array!(Z8Array!Z8Guid)";
        case ValueType.binaryArray: return "Z8Array!Z8Binary";
        case ValueType.binaryMatrix: return "Z8Array!(Z8Array!Z8Binary)";
        case ValueType.datespanArray: return "Z8Array!Z8Datespan";
        case ValueType.datespanMatrix: return "Z8Array!(Z8Array!Z8Datespan)";
        case ValueType.dateArray: return "Z8Array!Z8Date";
        case ValueType.dateMatrix: return "Z8Array!(Z8Array!Z8Date)";
        case ValueType.geometryArray: return "Z8Array!Z8Geometry";
        case ValueType.geometryMatrix: return "Z8Array!(Z8Array!Z8Geometry)";
        case ValueType.fileArray: return "Z8Array!Z8File";
        case ValueType.fileMatrix: return "Z8Array!(Z8Array!Z8File)";
        case ValueType.exceptionArray: return "Z8Array!Throwable";
        case ValueType.exceptionMatrix: return "Z8Array!(Z8Array!Throwable)";
        case ValueType.encodingArray: return "Z8Array!Z8Encoding";
        case ValueType.encodingMatrix: return "Z8Array!(Z8Array!Z8Encoding)";
        case ValueType.ftsQueryArray: return "Z8Array!Z8FtsQueryType";
        case ValueType.ftsQueryMatrix: return "Z8Array!(Z8Array!Z8FtsQueryType)";
        case ValueType.ftsArray: return "Z8Array!Z8Fts";
        case ValueType.ftsMatrix: return "Z8Array!(Z8Array!Z8Fts)";
        case ValueType.nullType: assert(0, "null has no concrete D type");
        case ValueType.nullableString: return "wstring";
        case ValueType.enumType: assert(objectClass !is null); return objectClass.emittedName;
        case ValueType.enumArray: assert(objectClass !is null); return "Z8Array!(" ~ objectClass.emittedName ~ ")";
        case ValueType.enumMatrix: assert(objectClass !is null); return "Z8Array!(Z8Array!(" ~ objectClass.emittedName ~ "))";
        case ValueType.optionalInt: return "Z8Optional!long";
        case ValueType.optionalBool: return "Z8Optional!bool";
        case ValueType.optionalDecimal: return "Z8Optional!Z8Decimal";
        default: assert(0, "unsupported D type");
    }
}
/// The Java runtime stores strings as UTF-16; preserve its code-unit ordering.
private string emitStringLiteral(string text) {
    return emitWStringLiteral(decodeStringLiteral(text));
}

/// Emit readable UTF-16 literals, falling back to code units for lone surrogates.
private string emitWStringLiteral(const(wchar)[] value) {
    string literal = `"`;
    for (size_t i = 0; i < value.length; ++i) {
        auto c = value[i];
        switch (c) {
            case '"': literal ~= `\"`; break;
            case '\\': literal ~= `\\`; break;
            case '\b': literal ~= `\b`; break;
            case '\f': literal ~= `\f`; break;
            case '\n': literal ~= `\n`; break;
            case '\r': literal ~= `\r`; break;
            case '\t': literal ~= `\t`; break;
            default:
                if (c >= 0xD800 && c <= 0xDBFF) {
                    if (i + 1 == value.length || value[i + 1] < 0xDC00 || value[i + 1] > 0xDFFF)
                        return emitWStringCodeUnits(value);
                    literal ~= value[i .. i + 2].to!string;
                    ++i;
                } else if (c >= 0xDC00 && c <= 0xDFFF) {
                    return emitWStringCodeUnits(value);
                } else if (c < 0x20 || c == 0x7F || c == 0x85 || c == 0x2028 || c == 0x2029) {
                    // formatDSource treats the Unicode separators as line breaks.
                    literal ~= format("\\u%04X", cast(uint)c);
                } else {
                    literal ~= value[i .. i + 1].to!string;
                }
                break;
        }
    }
    return `z8_string_new(` ~ literal ~ `"w)`;
}

private string emitRawWStringLiteral(const(wchar)[] value) {
    auto result = emitWStringLiteral(value);
    enum prefix = "z8_string_new(";
    assert(result.startsWith(prefix) && result[$ - 1] == ')');
    return result[prefix.length .. $ - 1];
}

private string emitAttributeValue(TypeAttribute attribute) {
    if (attribute.expression !is null) {
        auto value = emitExpr(attribute.expression);
        if (attribute.expressionType == ValueType.fileType)
            value = "z8_file_to_string(" ~ value ~ ")";
        else if (attribute.expressionType == ValueType.exceptionType)
            value = "z8_exception_to_java_string(" ~ value ~ ")";
        if (attribute.expression.convertToString == ValueType.selfType)
            value = "z8_attribute_from(" ~ value ~ ", " ~ emitWStringLiteral(attribute.name.text.to!wstring) ~ ")";
        return "z8_string_new(z8_string_required(" ~ value ~ "))";
    }
    if (attribute.hasValue && attribute.value.kind == TokenKind.dateLiteral) {
        if (attribute.dateTickCaptured)
            return emitWStringLiteral((attribute.capturedDateTicks.to!string ~ "L").to!wstring);
        return "z8_string_new((z8_date_ticks(z8_date_literal(z8_to_utf8(" ~
            emitWStringLiteral(attribute.value.text[1 .. $ - 1].to!wstring) ~
            ")))).to!string.to!wstring ~ \"L\"w)";
    }
    return emitWStringLiteral(attributeLiteralValue(attribute));
}

private string emitWStringCodeUnits(const(wchar)[] value) {
    string[] units;
    foreach (c; value) units ~= format("cast(wchar)0x%04X", cast(uint)c);
    return "z8_string_new([" ~ units.join(", ") ~ "].idup)";
}

unittest {
    assert(emitWStringLiteral([cast(wchar) 0xD800]) ==
        "z8_string_new([cast(wchar)0xD800].idup)");
    assert(emitWStringLiteral([cast(wchar) 0xDC00]) ==
        "z8_string_new([cast(wchar)0xDC00].idup)");
}
private string dStorageType(ValueType type, Program objectClass = null, Program[] keyObjectClasses = null) {
    return type == ValueType.intType ? "Z8Optional!long" : type == ValueType.boolType ? "Z8Optional!bool" : type == ValueType.decimalType ? "Z8Optional!Z8Decimal" : dType(type, objectClass, keyObjectClasses);
}
// Cached only while walking one expression spine; D's module
// globals are thread-local, and overrides used by argument staging take priority.
private string[Expression] expressionSpineEmissionCache;
private string emitExpr(Expression e) {
    if (!e.emittedOverride.length) {
        if (auto cached = e in expressionSpineEmissionCache) return *cached;
        if ((e.kind == ExprKind.binary || e.kind == ExprKind.memberCall)) {
            Expression[] chain;
            for (auto node = e; (node.kind == ExprKind.binary || node.kind == ExprKind.memberCall) && node.left !is null && !node.emittedOverride.length && !(node in expressionSpineEmissionCache); node = node.left)
                chain ~= node;
            if (chain.length > 1) {
                scope (exit) foreach (node; chain) expressionSpineEmissionCache.remove(node);
                foreach_reverse (node; chain) expressionSpineEmissionCache[node] = emitExprSingle(node);
                return expressionSpineEmissionCache[e];
            }
        }
    }
    return emitExprSingle(e);
}
private string emitExprSingle(Expression e) {
    string value;
    bool deferArguments;
    if (!e.emittedOverride.length && e.kind == ExprKind.memberCall && !e.instanceCall && !e.targetClass.length)
        foreach (argument; e.arguments) if (argument.optionalRequired) deferArguments = true;
    if (e.emittedOverride.length) value = e.emittedOverride;
    else if (deferArguments) {
        auto suffix = e.token.position.offset.to!string;
        value = "(() { ";
        string savedReceiver;
        if (!e.builtinCall.length) {
            savedReceiver = e.left.emittedOverride;
            auto name = "z8_receiver_" ~ suffix;
            value ~= "auto " ~ name ~ " = " ~ emitExpr(e.left) ~ "; ";
            e.left.emittedOverride = name;
        }
        string[] savedOverrides;
        ValueType[] savedBinaryConversions;
        ValueType[] savedStringConversions;
        bool[] savedPromotions;
        bool[] savedFileConversions, savedExceptionConversions, savedExceptionObjectConversions, savedPrimaryArrayConversions, savedPrimaryMapConversions, savedPrimaryMapKeyConversions, savedPrimaryNestedMapConversions, savedDateConversions, savedSqlBoolConversions, savedSqlIntConversions, savedSqlDecimalConversions, savedSqlIntDecimalConversions, savedSqlStringConversions;
        Method[] savedUserConversions;
        ValueType[] savedCollectionTypes;
        Program[] savedCollectionClasses;
        Program[][] savedCollectionKeys;
        foreach (i, argument; e.arguments) {
            savedOverrides ~= argument.emittedOverride;
            savedUserConversions ~= argument.userConversion;
            savedCollectionTypes ~= argument.collectionConversionType;
            savedCollectionClasses ~= argument.collectionConversionClass;
            savedCollectionKeys ~= [argument.collectionConversionKeyClasses];
            savedBinaryConversions ~= argument.convertToBinary;
            savedFileConversions ~= argument.makeFile;
            savedExceptionConversions ~= argument.makeException;
            savedExceptionObjectConversions ~= argument.convertExceptionObject;
            savedPrimaryArrayConversions ~= argument.convertScalarPrimaryArray;
            savedPrimaryMapConversions ~= argument.convertPrimaryMapValue;
            savedPrimaryMapKeyConversions ~= argument.convertPrimaryMapKey;
            savedPrimaryNestedMapConversions ~= argument.convertPrimaryNestedMap;
            savedDateConversions ~= argument.convertToDate;
            savedSqlBoolConversions ~= argument.convertToSqlBool;
            savedSqlIntConversions ~= argument.convertToSqlInt;
            savedSqlDecimalConversions ~= argument.convertToSqlDecimal;
            savedSqlIntDecimalConversions ~= argument.convertSqlIntToDecimal;
            savedSqlStringConversions ~= argument.convertToSqlString;
            auto required = argument.optionalRequired, promote = argument.promoteToDecimal;
            auto convert = argument.convertToString;
            savedPromotions ~= promote; savedStringConversions ~= convert;
            if (required) { argument.optionalRequired = false; argument.promoteToDecimal = false; argument.convertToString = ValueType.voidType; argument.convertToDate = false; argument.convertToSqlBool = false; argument.convertToSqlInt = false; argument.convertToSqlDecimal = false; argument.convertSqlIntToDecimal = false; argument.convertToSqlString = false; }
            auto name = "z8_arg_" ~ suffix ~ "_" ~ i.to!string;
            value ~= "auto " ~ name ~ " = " ~ emitExpr(argument) ~ "; ";
            argument.optionalRequired = required; argument.promoteToDecimal = required && promote;
            argument.convertToString = required ? convert : ValueType.voidType;
            argument.convertToBinary = ValueType.voidType;
            argument.makeFile = false; argument.makeException = false; argument.convertExceptionObject = false; argument.convertScalarPrimaryArray = false; argument.convertPrimaryMapValue = false; argument.convertPrimaryMapKey = false; argument.convertPrimaryNestedMap = false;
            argument.convertToDate = required ? savedDateConversions[$ - 1] : false;
            argument.convertToSqlBool = required && savedSqlBoolConversions[$ - 1];
            argument.convertToSqlInt = required && savedSqlIntConversions[$ - 1];
            argument.convertToSqlDecimal = required && savedSqlDecimalConversions[$ - 1];
            argument.convertSqlIntToDecimal = required && savedSqlIntDecimalConversions[$ - 1];
            argument.convertToSqlString = required && savedSqlStringConversions[$ - 1];
            argument.emittedOverride = name;
            argument.userConversion = null;
            argument.collectionConversionType = ValueType.voidType;
        }
        value ~= "return " ~ emitExprRaw(e) ~ "; })()";
        if (!e.builtinCall.length) e.left.emittedOverride = savedReceiver;
        foreach (i, argument; e.arguments) {
            argument.emittedOverride = savedOverrides[i];
            argument.userConversion = savedUserConversions[i];
            argument.collectionConversionType = savedCollectionTypes[i];
            argument.collectionConversionClass = savedCollectionClasses[i];
            argument.collectionConversionKeyClasses = savedCollectionKeys[i];
            argument.promoteToDecimal = savedPromotions[i]; argument.convertToString = savedStringConversions[i];
            argument.convertToBinary = savedBinaryConversions[i];
            argument.makeFile = savedFileConversions[i]; argument.makeException = savedExceptionConversions[i];
            argument.convertExceptionObject = savedExceptionObjectConversions[i];
            argument.convertScalarPrimaryArray = savedPrimaryArrayConversions[i];
            argument.convertPrimaryMapValue = savedPrimaryMapConversions[i];
            argument.convertPrimaryMapKey = savedPrimaryMapKeyConversions[i];
            argument.convertPrimaryNestedMap = savedPrimaryNestedMapConversions[i];
            argument.convertToDate = savedDateConversions[i];
            argument.convertToSqlBool = savedSqlBoolConversions[i];
            argument.convertToSqlInt = savedSqlIntConversions[i];
            argument.convertToSqlDecimal = savedSqlDecimalConversions[i];
            argument.convertSqlIntToDecimal = savedSqlIntDecimalConversions[i];
            argument.convertToSqlString = savedSqlStringConversions[i];
        }
    } else value = emitExprRaw(e);
    if (!e.emittedOverride.length && e.kind == ExprKind.memberCall &&
        ((e.inferredType == ValueType.stringType && ["toString", "substring", "left", "right", "charAt", "trim", "trimLeft", "trimRight",
            "padLeft", "padRight", "insert", "replace", "toLowerCase", "toUpperCase", "replaceFirst", "replaceAll", "format", "getGroup"].canFind(e.token.text)) ||
         ["z8_string_replicate", "z8_string_concat", "z8_string_fromBinary",
          "z8_file_read", "z8_file_toJson", "z8_file_to_string", "z8_file_name", "z8_file_baseName",
          "z8_file_extension", "z8_file_fileName", "z8_file_folder", "z8_file_baseName_instance",
          "z8_file_extension_instance", "z8_binary_base_name", "z8_binary_extension", "z8_binary_to_string",
          "z8_guid_to_string", "z8_primary_to_string", "z8_geometry_to_string", "z8_geometry_toGeoJson",
          "z8_date_toString", "z8_date_toIsoString", "z8_datespan_to_string"].canFind(e.builtinCall)))
        value = "z8_string_new(" ~ value ~ ")";
    if (!e.emittedOverride.length && e.priorityMethod !is null) {
        auto count = e.parenthesisCount - (e.firstParenthesisIsConditional ? 1 : 0);
        foreach (_; 0 .. count) value = "z8_nonnull(" ~ value ~ ")." ~ methodDName(e.priorityMethod) ~ "()";
    }
    if (!e.emittedOverride.length && e.sqlBoolPriority) {
        auto count = e.parenthesisCount - (e.firstParenthesisIsConditional ? 1 : 0);
        foreach (_; 0 .. count) value = "z8_sql_bool_group(" ~ value ~ ")";
    }
    if (!e.emittedOverride.length && e.sqlIntPriority) {
        auto count = e.parenthesisCount - (e.firstParenthesisIsConditional ? 1 : 0);
        foreach (_; 0 .. count) value = "z8_sql_int_group(" ~ value ~ ")";
    }
    if (!e.emittedOverride.length && e.sqlDecimalPriority) {
        auto count = e.parenthesisCount - (e.firstParenthesisIsConditional ? 1 : 0);
        foreach (_; 0 .. count) value = "z8_sql_decimal_group(" ~ value ~ ")";
    }
    if (!e.emittedOverride.length && e.sqlStringPriority) {
        auto count = e.parenthesisCount - (e.firstParenthesisIsConditional ? 1 : 0);
        foreach (_; 0 .. count) value = "z8_sql_string_group(" ~ value ~ ")";
    }
    if (!e.emittedOverride.length && e.sqlGuidPriority) {
        auto count = e.parenthesisCount - (e.firstParenthesisIsConditional ? 1 : 0);
        foreach (_; 0 .. count) value = "z8_sql_guid_group(" ~ value ~ ")";
    }
    if (!e.emittedOverride.length && e.sqlDatePriority) {
        auto count = e.parenthesisCount - (e.firstParenthesisIsConditional ? 1 : 0);
        foreach (_; 0 .. count) value = "z8_sql_date_group(" ~ value ~ ")";
    }
    if (!e.emittedOverride.length && e.sqlDatespanPriority) {
        auto count = e.parenthesisCount - (e.firstParenthesisIsConditional ? 1 : 0);
        foreach (_; 0 .. count) value = "z8_sql_datespan_group(" ~ value ~ ")";
    }
    if (!e.emittedOverride.length && e.sqlGeometryPriority) {
        auto count = e.parenthesisCount - (e.firstParenthesisIsConditional ? 1 : 0);
        foreach (_; 0 .. count) value = "z8_sql_geometry_group(" ~ value ~ ")";
    }
    if (e.collectionConversionType != ValueType.voidType)
        value = "z8_object_collection_view!(" ~ dType(e.collectionConversionType, e.collectionConversionClass, e.collectionConversionKeyClasses) ~ ")(" ~ value ~ ")";

    if (e.userConversion !is null) value = "z8_nonnull(" ~ value ~ ")." ~ methodDName(e.userConversion) ~ "()";
    if (e.nonNullStringResult) value = "z8_string_or_empty(" ~ value ~ ")";
    if (e.optionalRequired) value = "z8_optional_require(" ~ value ~ ")";
    if (e.convertToSqlBool) value = "z8_sql_bool_const(" ~ value ~ ")";
    if (e.convertToSqlInt) value = "z8_sql_int_const(" ~ value ~ ")";
    if (e.convertToSqlDecimal) value = "z8_sql_decimal_const(" ~ value ~ ")";
    if (e.convertSqlIntToDecimal) value = "z8_sql_decimal_from_int(" ~ value ~ ")";
    if (e.convertToSqlString) value = "z8_sql_string_const(" ~ value ~ ")";
    if (e.convertToSqlGuid) value = "z8_sql_guid_const(" ~ value ~ ")";
    if (e.convertToSqlDate) value = "z8_sql_date_const(" ~ value ~ ")";
    if (e.convertToSqlDatespan) value = "z8_sql_datespan_const(" ~ value ~ ")";
    if (e.convertToSqlGeometry) value = "z8_sql_geometry_const(" ~ value ~ ")";
    if (e.nullableStringMode == NullableStringMode.required) value = "z8_string_required(" ~ value ~ ")";
    if (e.nullableStringMode == NullableStringMode.nullAsEmpty) value = "z8_string_or_empty(" ~ value ~ ")";
    if (e.kind == ExprKind.conditional && isNullableReference(e.inferredType))
        value = "cast(" ~ dType(e.inferredType, e.objectClass, e.keyObjectClasses) ~ ")(" ~ value ~ ")";
    if (e.promoteToDecimal) value = "z8_decimal_from_int(" ~ value ~ ")";
    if (e.optionalWrap) value = "z8_optional_wrap(" ~ value ~ ")";
    if (e.boxPrimary) value = "z8_primary_box(" ~ value ~ ")";
    if (e.makeFile) value = "z8_file_from_path(" ~ value ~ ")";
    if (e.makeException) value = "new Z8Exception(z8_to_utf8(z8_string_required(" ~ value ~ ")))";
    if (e.convertExceptionObject) value = "z8_exception_from_object(" ~ value ~ ")";
    if (e.convertScalarPrimaryArray) value = "z8_primary_array_view(" ~ value ~ ")";
    if (e.convertPrimaryNestedMap) {
        if (e.primaryNestedMapKeyClass !is null) value = "z8_primary_nested_object_key_map_view!(" ~ e.primaryNestedMapKeyClass.emittedName ~ ")(" ~ value ~ ")";
        else value = "z8_primary_nested_map_view(" ~ value ~ ")";
    }
    if (e.convertPrimaryMapKey) {
        value = "z8_primary_key_map_view(" ~ value ~ ")";
        if (e.primaryMapKeyTargetType != ValueType.voidType)
            value = "z8_object_collection_view!(" ~ dType(e.primaryMapKeyTargetType, e.primaryMapKeyTargetClass, e.primaryMapKeyTargetKeys) ~ ")(" ~ value ~ ")";
    }
    if (e.convertPrimaryMapValue) {
        if (e.primaryMapKeyClass !is null) value = "z8_primary_object_key_map_view!(" ~ e.primaryMapKeyClass.emittedName ~ ")(" ~ value ~ ")";
        else value = "z8_primary_map_view(" ~ value ~ ")";
    }
    if (e.convertToDate) value = "z8_date_from_ticks(" ~ value ~ ")";
    if (e.convertToBinary == ValueType.fileType) return "z8_file_to_binary(" ~ value ~ ")";
    if (e.convertToBinary == ValueType.stringType || e.convertToBinary == ValueType.nullableString) return "z8_binary_from_string(" ~ value ~ ")";
    if (e.convertToString == ValueType.intType) return "(" ~ value ~ ").to!string.to!wstring";
    if (e.convertToString == ValueType.boolType) return "(" ~ value ~ " ? \"true\"w : \"false\"w)";
    if (e.convertToString == ValueType.decimalType) return "(" ~ value ~ ").z8_string()";
    if (e.convertToString == ValueType.primaryType) return "z8_primary_to_string(" ~ value ~ ")";
    if (e.convertToString == ValueType.binaryType) return "z8_binary_to_string(" ~ value ~ ")";
    if (e.convertToString == ValueType.guidType) return "z8_guid_to_string(" ~ value ~ ")";
    if (e.convertToString == ValueType.datespanType) return "z8_datespan_to_string(" ~ value ~ ")";
    if (e.convertToString == ValueType.fileType) return "z8_file_path(" ~ value ~ ")";
    if (e.convertToString == ValueType.exceptionType) return "z8_string_or_empty(z8_message(z8_nonnull(" ~ value ~ ")))";
    if (e.convertToString == ValueType.dateType) return "z8_date_toString(" ~ value ~ ")";
    if (e.convertToString == ValueType.geometryType) return "z8_geometry_to_string(" ~ value ~ ")";
    return value;
}
private string emitReceiver(Expression e) {
    if (e.kind == ExprKind.superRef) return "(" ~ emitExpr(e) ~ ")";
    return "z8_nonnull(" ~ emitExpr(e) ~ (e.earlyFieldInitialization ? ", -1" : e.fieldInitialization ? ", 0" : "") ~ ")";
}
// DMD can incorrectly fold a class cast applied directly to a conditional.
// Bind that expression before the dynamic cast and evaluate it only once.
private string emitInstanceOfCast(Expression value, string target, bool viaObject = false) {
    auto source = emitExpr(value);
    if (value.kind == ExprKind.conditional) {
        auto operand = viaObject ? "cast(Object)z8_instanceof_value" : "z8_instanceof_value";
        return "(() { auto z8_instanceof_value = " ~ source ~ "; return cast(" ~ target ~ ")(" ~ operand ~ ") !is null; })()";
    }
    if (viaObject) source = "cast(Object)(" ~ source ~ ")";
    return "(cast(" ~ target ~ ")(" ~ source ~ ") !is null)";
}

private string emitExprRaw(Expression e) {
    final switch (e.kind) {
        case ExprKind.integer:
            return "(cast(long)(" ~ e.token.text.replace(" ", "").replace("\t", "") ~ "))";
        case ExprKind.decimalLiteral:
            return "z8_decimal_literal(\"" ~ canonicalDecimalLiteral(e.token) ~ "\")";
        case ExprKind.boolean: return e.token.text;
        case ExprKind.stringLiteral: return emitStringLiteral(e.token.text);
        case ExprKind.guidLiteral: return "z8_guid_literal(\"" ~ e.token.text[1 .. $ - 1] ~ "\")";
        case ExprKind.binaryLiteral: return "z8_binary_literal(\"" ~ e.token.text[1 .. $ - 1] ~ "\")";
        case ExprKind.datespanLiteral: return "z8_datespan_literal(\"" ~ e.token.text[1 .. $ - 1] ~ "\")";
        case ExprKind.dateLiteral: return "z8_date_literal(\"" ~ e.token.text[1 .. $ - 1] ~ "\")";
        case ExprKind.nullLiteral: return isOptionalPrimitive(e.inferredType) ? dType(e.inferredType) ~ ".init" : e.inferredType == ValueType.voidType ? "null" : "cast(" ~ dType(e.inferredType, e.objectClass, e.keyObjectClasses) ~ ")null";
        case ExprKind.arrayLiteral:
            if (isMap(e.inferredType)) {
                string body = "(() {\n";
                foreach (i, entry; e.arguments)
                    body ~= dStorageType(mapKeyType(e.inferredType), outerMapKeyClass(e.inferredType, e.keyObjectClasses)) ~ " z8_key_" ~ i.to!string ~ " = " ~ emitExpr(entry.left) ~ ";\n";
                auto valueType = dStorageType(mapValueType(e.inferredType), e.objectClass, innerMapKeyClasses(e.inferredType, e.keyObjectClasses));
                foreach (i, entry; e.arguments)
                    body ~= valueType ~ " z8_value_" ~ i.to!string ~ " = " ~ emitExpr(entry.right) ~ ";\n";
                body ~= "auto z8_result = new " ~ dType(e.inferredType, e.objectClass, e.keyObjectClasses) ~ "();\n";
                foreach (i, entry; e.arguments)
                    body ~= "z8_result.z8_add(z8_key_" ~ i.to!string ~ ", z8_value_" ~ i.to!string ~ ");\n";
                return body ~ "return z8_result;\n})()";
            }
            string[] elements; foreach (element; e.arguments)
                elements ~= (e.inferredType == ValueType.selfArray || e.inferredType == ValueType.enumArray) ? "cast(" ~ e.objectClass.emittedName ~ ")(" ~ emitExpr(element) ~ ")" :
                    e.inferredType == ValueType.sqlPrimaryArray ? "cast(Z8SqlPrimary)(" ~ emitExpr(element) ~ ")" : emitExpr(element);
            return "new " ~ dType(e.inferredType, e.objectClass, e.keyObjectClasses) ~ "(" ~ (elements.length ? "[" ~ elements.join(", ") ~ "]" ~ ([ValueType.intArray, ValueType.boolArray, ValueType.decimalArray].canFind(e.inferredType) ? ", true" : "") : "") ~ ")";
        case ExprKind.mapEntry: assert(0, "map entries are emitted by their initializer");
        case ExprKind.variable: return e.isCapture ? "this.z8_capture_" ~ e.token.text : e.isField ? (e.targetClass.length ? e.targetClass ~ ".f_" : "this.f_") ~ e.token.text : "v_" ~ e.token.text;
        case ExprKind.selfRef: return "this";
        case ExprKind.superRef: return "super";
        case ExprKind.containerRef:
            return "z8_get_container!(" ~ e.objectClass.emittedName ~ ")(" ~ (e.left is null ? "this" : emitExpr(e.left)) ~ ")";
        case ExprKind.newSelf:
            if (e.inferredType == ValueType.intType) return "0L";
            if ([ValueType.boolType, ValueType.decimalType, ValueType.stringType, ValueType.guidType, ValueType.binaryType,
                 ValueType.datespanType, ValueType.dateType, ValueType.geometryType, ValueType.fileType, ValueType.exceptionType].canFind(e.inferredType))
                return defaultValue(e.inferredType);
            if (e.inferredType == ValueType.ftsType) return "new Z8Fts()";
            if (e.inferredType == ValueType.sqlBoolType) return "z8_sql_bool_const(false)";
            if (e.inferredType == ValueType.sqlIntType) return "z8_sql_int_const(0L)";
            if (e.inferredType == ValueType.sqlDecimalType) return "z8_sql_decimal_const(z8_decimal_from_int(0))";
            if (e.inferredType == ValueType.sqlStringType) return "z8_sql_string_const(z8_string_new(\"\"w))";
            if (e.inferredType == ValueType.sqlGuidType) return "z8_sql_guid_const(z8_guid_zero())";
            if (e.inferredType == ValueType.sqlDateType) return "z8_sql_date_const(z8_date_now())";
            if (e.inferredType == ValueType.sqlDatespanType) return "z8_sql_datespan_const(new Z8Datespan())";
            if (e.inferredType == ValueType.sqlBinaryType) return "new Z8SqlBinary()";
            if (e.inferredType == ValueType.sqlGeometryType) return "z8_sql_geometry_const(new Z8Geometry())";
            if (e.inferredType == ValueType.sqlPrimaryType) return "new Z8SqlPrimary()";
            return (isPrimaryClass(e.objectClass) ? "z8_new_primary!(" : "z8_new!(") ~ e.objectClass.emittedName ~ ")(" ~ (e.newHasContainer ? "this" : "") ~ ")";
        case ExprKind.field:
            if (e.nativeField.length) return "z8_nonnull(" ~ emitExpr(e.left) ~ ")." ~ e.nativeField;
            if (e.binaryNameField) return "z8_nonnull(" ~ emitExpr(e.left) ~ ").name";
            if (e.enumConstant) return e.targetClass ~ ".e_" ~ e.token.text;
            if (e.staticInstanceField)
                return "z8_static_field(" ~ emitReceiver(e.left) ~ ", " ~ e.targetClass ~ ".f_" ~ e.token.text ~ ")";
            return (e.targetClass.length ? e.targetClass : emitReceiver(e.left)) ~ ".f_" ~ e.token.text;
        case ExprKind.call:
            string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
            return (e.targetClass.length ? e.targetClass ~ "." : "") ~ "m_" ~ e.token.text ~ "(" ~ args.join(", ") ~ ")";
        case ExprKind.memberCall:
            if (e.builtinCall.length) {
                string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
                if (e.builtinCall == "z8_sql_geometry_point") return e.builtinCall ~ "(" ~ args.join(", ") ~ ")";
                if (e.builtinCall.startsWith("z8_regex_") || e.builtinCall == "z8_string_format" || e.builtinCall.startsWith("z8_sql_"))
                    return e.builtinCall ~ "(" ~ emitExpr(e.left) ~ (args.length ? ", " ~ args.join(", ") : "") ~ ")";
                if ((e.inferredType == ValueType.binaryType || e.inferredType == ValueType.datespanType || e.inferredType == ValueType.dateType || e.inferredType == ValueType.geometryType || e.inferredType == ValueType.fileType) && e.left !is null)
                    return e.builtinCall ~ "(" ~ emitExpr(e.left) ~ (args.length ? ", " ~ args.join(", ") : "") ~ ")";
                if (e.builtinCall == "z8_primary_to_string" || e.builtinCall == "z8_primary_hash" || e.builtinCall == "z8_primary_hash_value" ||
                    e.builtinCall == "z8_user_primary_string" || e.builtinCall == "z8_user_primary_hash" ||
                    e.builtinCall == "z8_exception_object_message" || e.builtinCall == "z8_exception_object_stacktrace" ||
                    ["z8_guid_to_string", "z8_guid_hash", "z8_guid_major", "z8_guid_minor", "z8_guid_components"].canFind(e.builtinCall))
                    return e.builtinCall ~ "(" ~ emitExpr(e.left) ~ ")";
                return e.builtinCall ~ "(" ~ args.join(", ") ~ ")";
            }
            if (e.optionalDecimalReceiver) {
                string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
                return "z8_optional_decimal_call!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ (args.length ? ", " ~ args.join(", ") : "") ~ ")";
            }
            if (e.optionalBoolReceiver) return "(z8_optional_require(" ~ emitExpr(e.left) ~ ") ? \"true\"w : \"false\"w)";
            if (e.optionalIntReceiver) {
                string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
                return "z8_optional_int_call!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ (args.length ? ", " ~ args.join(", ") : "") ~ ")";
            }
            if (e.nullableStringReceiver) {
                string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
                return "z8_nullable_string_call!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ (args.length ? ", " ~ args.join(", ") : "") ~ ")";
            }
            if (e.staticInstanceCall) {
                string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
                auto call = e.targetClass ~ ".m_" ~ e.token.text ~ "(" ~ args.join(", ") ~ ")";
                if (e.left.kind == ExprKind.superRef) return call;
                return "({ auto z8_receiver = " ~ emitReceiver(e.left) ~ "; return " ~ call ~ "; })()";
            }
            if (e.instanceCall) {
                string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
                if (e.namedConversion !is null) return emitReceiver(e.left) ~ "." ~ methodDName(e.namedConversion) ~ "()";
                return emitReceiver(e.left) ~ ".m_" ~ e.token.text ~ "(" ~ args.join(", ") ~ ")";
            }
            if (e.targetClass.length) {
                string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
                return e.targetClass ~ ".m_" ~ e.token.text ~ "(" ~ args.join(", ") ~ ")";
            }
            if (isArray(e.inferredType)) {
                if (e.inferredType == ValueType.enumArray && e.token.text == "join") {
                    auto enumClass = e.objectClass;
                    string[] values, names, order, texts;
                    if (!enumJoinNames(enumClass, order, texts)) throw new Exception("enum string representation was not resolved");
                    foreach (i, value; order) {
                        values ~= enumClass.emittedName ~ ".e_" ~ value;
                        names ~= emitWStringLiteral(texts[i].to!wstring);
                    }
                    auto separator = e.arguments.length ? ", " ~ emitExpr(e.arguments[0]) : "";
                    return "z8_enum_array_join(" ~ emitExpr(e.left) ~ ", cast(" ~ enumClass.emittedName ~ "[])[" ~ values.join(", ") ~ "], cast(wstring[])[" ~ names.join(", ") ~ "]" ~ separator ~ ")";
                }
                if (e.inferredType == ValueType.encodingArray && e.token.text == "sort")
                    return "z8_encoding_array_sort(" ~ emitExpr(e.left) ~ ")";
                if (e.inferredType == ValueType.ftsQueryArray && e.token.text == "sort")
                    return "z8_fts_query_array_sort(" ~ emitExpr(e.left) ~ ")";
                if (e.inferredType == ValueType.enumArray && e.token.text == "sort") {
                    auto enumClass = e.objectClass;
                    string[] values, order;
                    if (!enumSortOrder(enumClass, order)) throw new Exception("enum sort order was not resolved");
                    foreach (value; order) values ~= enumClass.emittedName ~ ".e_" ~ value;
                    return "z8_enum_array_sort(" ~ emitExpr(e.left) ~ ", cast(" ~ enumClass.emittedName ~ "[])[" ~ values.join(", ") ~ "])";
                }
                string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
                return "z8_invoke!\"z8_" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ (args.length ? ", " ~ args.join(", ") : "") ~ ")";
            }
            if (isMap(e.inferredType)) {
                if (e.token.text == "add" && e.arguments.length == 2 &&
                    e.arguments[0].kind == ExprKind.nullLiteral && e.arguments[1].kind == ExprKind.nullLiteral)
                    return "z8_map_add_null_pair!(" ~ dStorageType(mapValueType(e.inferredType), e.objectClass, e.keyObjectClasses) ~ ")(" ~ emitExpr(e.left) ~ ")";
                string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
                return "z8_invoke!\"z8_" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ (args.length ? ", " ~ args.join(", ") : "") ~ ")";
            }
            if (e.inferredType == ValueType.exceptionType) return (e.token.text == "getStackTrace" ? "z8_stacktrace(" : "z8_message(") ~ "z8_nonnull(" ~ emitExpr(e.left) ~ "))";
            if (e.inferredType == ValueType.decimalType) {
                auto receiver = "(" ~ emitExpr(e.left) ~ ")";
                if (e.token.text == "toString") return receiver ~ ".z8_string()";
                if (["signum", "ceil", "floor"].canFind(e.token.text)) return receiver ~ ".z8_" ~ e.token.text ~ "()";
                if (["abs", "sin", "cos", "tan", "asin", "acos", "atan", "sinh", "cosh", "tanh", "toRadians", "toDegrees", "exp", "ln", "log10", "sqrt", "cbrt", "power"].canFind(e.token.text)) {
                    string[] args; foreach (arg; e.arguments) args ~= emitExpr(arg);
                    return "z8_decimal_math!\"" ~ e.token.text ~ "\"(" ~ receiver ~ (args.length ? ", " ~ args.join(", ") : "") ~ ")";
                }
                if (!e.arguments.length) return receiver ~ ".z8_round_int()";
                string[] args; foreach (arg; e.arguments) args ~= emitExpr(arg);
                return receiver ~ ".z8_round(" ~ args.join(", ") ~ ")";
            }
            if (e.inferredType == ValueType.intType) {
                string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
                return "z8_int_" ~ e.token.text ~ "(" ~ emitExpr(e.left) ~ (args.length ? ", " ~ args.join(", ") : "") ~ ")";
            }
            if (e.inferredType == ValueType.boolType) return "(" ~ emitExpr(e.left) ~ " ? \"true\"w : \"false\"w)";
            if (e.token.text == "toString") return emitExpr(e.left);
            if (e.token.text != "length" && e.token.text != "isEmpty") {
                string[] args; foreach (a; e.arguments) args ~= emitExpr(a);
                return "z8_str_" ~ e.token.text ~ "(" ~ emitExpr(e.left) ~ (args.length ? ", " ~ args.join(", ") : "") ~ ")";
            }
            auto value = "(" ~ emitExpr(e.left) ~ ").length";
            return e.token.text == "length" ? "cast(long)(" ~ value ~ ")" : "(" ~ value ~ " == 0)";
        case ExprKind.index:
            if (isMap(e.inferredType)) return "z8_invoke!\"z8_get\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.inferredType == ValueType.selfArray) return "z8_object_array_get(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.inferredType == ValueType.stringArray) return "z8_string_array_get(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if ([ValueType.guidArray, ValueType.fileArray, ValueType.binaryArray, ValueType.datespanArray, ValueType.dateArray, ValueType.geometryArray].canFind(e.inferredType))
                return "z8_reference_array_get(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if ([ValueType.intArray, ValueType.boolArray, ValueType.decimalArray].canFind(e.inferredType))
                return "z8_primitive_array_get(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            return "z8_array_at(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
        case ExprKind.castExpr:
            if (e.nullObjectCast) {
                if (e.left.kind == ExprKind.nullLiteral) return "cast(" ~ e.objectClass.emittedName ~ ")null";
                // Repeated overload analysis can revisit a null-valued conditional
                // without an expected class; restore its cast context for emission.
                e.left.inferredType = e.castType; e.left.objectClass = e.objectClass;
                return "cast(" ~ e.objectClass.emittedName ~ ")(" ~ emitExpr(e.left) ~ ")";
            }
            if (e.exceptionObjectCast) return "z8_exception_cast_object!(" ~ e.objectClass.emittedName ~ ")(" ~ emitExpr(e.left) ~ ")";
            if (e.primaryCast) return "z8_primary_cast!(" ~ dType(e.castType, e.objectClass) ~ ")(" ~ emitExpr(e.left) ~ ")";
            if (e.sqlPrimaryCast) return "z8_cast!(" ~ dType(e.castType) ~ ")(" ~ emitExpr(e.left) ~ ")";
            return e.castType == ValueType.selfType ? "z8_cast!(" ~ e.objectClass.emittedName ~ ")(" ~ emitExpr(e.left) ~ ")" : emitExpr(e.left);
        case ExprKind.instanceOf:
            if (e.exceptionObjectInstanceOf) return "z8_exception_is_object!(" ~ e.objectClass.emittedName ~ ")(" ~ emitExpr(e.left) ~ ")";
            if (e.sqlPrimaryInstanceOf) return emitInstanceOfCast(e.left, dType(e.castType));
            if (e.exceptionInstanceOf) return emitInstanceOfCast(e.left, "Z8Exception");
            if (e.falseInstanceOf) {
                if (e.inferredType == ValueType.nullType) return "false";
                return "(() { auto z8_value = " ~ emitExpr(e.left) ~ "; return false; })()";
            }
            if (e.scalarInstanceOf) {
                if (isOptionalPrimitive(e.inferredType)) return "(!z8_optional_is_null(" ~ emitExpr(e.left) ~ "))";
                if ([ValueType.intType, ValueType.boolType, ValueType.decimalType].canFind(e.inferredType))
                    return "(() { auto z8_value = " ~ emitExpr(e.left) ~ "; return true; })()";
                return "(" ~ emitExpr(e.left) ~ " !is null)";
            }
            if (e.primaryInstanceOf) return "z8_primary_is!(" ~ dType(e.castType, e.objectClass) ~ ")(" ~ emitExpr(e.left) ~ ")";
            if (e.objectInstanceOf) return emitInstanceOfCast(e.left, e.objectClass.emittedName, true);
            return emitInstanceOfCast(e.left, e.objectClass.emittedName);
        case ExprKind.unary:
            if (e.sqlBoolOperator) return "z8_sql_bool_not(" ~ emitExpr(e.left) ~ ")";
            if (e.sqlIntOperator) return (e.token.text == "+" ? "z8_nonnull(" : e.token.text == "~" ? "z8_sql_int_bit_not(" : "z8_sql_int_negate(") ~ emitExpr(e.left) ~ ")";
            if (e.sqlDecimalOperator) return (e.token.text == "+" ? "z8_nonnull(" : "z8_sql_decimal_negate(") ~ emitExpr(e.left) ~ ")";
            if (e.userUnaryOperator) return emitReceiver(e.left) ~ "." ~ operatorDName(e.token.text) ~ "()";
            if (e.optionalDecimalUnary) return "(" ~ e.token.text ~ "z8_optional_require(" ~ emitExpr(e.left) ~ "))";
            if (e.optionalBoolUnary) return "(!z8_optional_require(" ~ emitExpr(e.left) ~ "))";
            if (e.optionalIntUnary) return "z8_optional_int_unary!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ")";
            return "(" ~ e.token.text ~ emitExpr(e.left) ~ ")";
        case ExprKind.binary:
            if (e.sqlBoolOperator) return "z8_sql_bool_binary!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.sqlIntOperator) return (e.sqlIntComparison ? "z8_sql_int_compare!\"" : "z8_sql_int_binary!\"") ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.sqlDecimalOperator) return (e.sqlDecimalComparison ? "z8_sql_numeric_compare!\"" : "z8_sql_decimal_binary!\"") ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.sqlStringOperator) return (e.sqlStringComparison ? "z8_sql_string_compare!\"" ~ e.token.text ~ "\"(" : "z8_sql_string_concat(") ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.sqlGuidOperator) return "z8_sql_guid_compare!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.sqlDateOperator) return "z8_sql_date_compare!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.sqlGeometryOperator) return "z8_sql_geometry_compare!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.sqlDateArithmetic) return "z8_sql_date_arithmetic!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.sqlDatespanOperator) return (e.sqlDatespanComparison ? "z8_sql_datespan_compare!\"" : "z8_sql_datespan_binary!\"") ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.userBinaryOperator) return emitReceiver(e.left) ~ "." ~ operatorDName(e.token.text) ~ "(" ~ emitExpr(e.right) ~ ")";
            if (e.dateBinary) return "z8_date_binary!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.fileBinary) return "z8_file_compare!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.optionalNullComparison) {
                auto value = e.optionalNullOnLeft ? e.right : e.left;
                return (e.token.text == "==" ? "" : "!") ~ "z8_optional_is_null(" ~ emitExpr(value) ~ ")";
            }
            if (e.optionalBoolBinary) {
                auto left = emitExpr(e.left), right = emitExpr(e.right);
                if (!e.optionalBoolLeft) left = "z8_optional_wrap(" ~ left ~ ")";
                if (!e.optionalBoolRight) right = "z8_optional_wrap(" ~ right ~ ")";
                return "z8_optional_bool_binary!\"" ~ e.token.text ~ "\"(" ~ left ~ ", " ~ right ~ ")";
            }
            if (e.optionalIntBinary) {
                auto left = emitExpr(e.left), right = emitExpr(e.right);
                if (!e.optionalIntLeft) left = "z8_optional_wrap(" ~ left ~ ")";
                if (!e.optionalIntRight) right = "z8_optional_wrap(" ~ right ~ ")";
                return "z8_optional_int_binary!\"" ~ e.token.text ~ "\"(" ~ left ~ ", " ~ right ~ ")";
            }
            if (e.optionalDecimalBinary) {
                auto left = emitExpr(e.left), right = emitExpr(e.right);
                if (!e.optionalDecimalLeft) left = "z8_optional_wrap(" ~ left ~ ")";
                if (!e.optionalDecimalRight) right = "z8_optional_wrap(" ~ right ~ ")";
                return "z8_optional_decimal_binary!\"" ~ e.token.text ~ "\"(" ~ left ~ ", " ~ right ~ ")";
            }
            if (e.optionalMixedIntDecimal) {
                auto left = emitExpr(e.left), right = emitExpr(e.right);
                if (!(e.optionalIntLeft || e.optionalDecimalLeft)) left = "z8_optional_wrap(" ~ left ~ ")";
                if (!(e.optionalIntRight || e.optionalDecimalRight)) right = "z8_optional_wrap(" ~ right ~ ")";
                return "z8_optional_mixed!(\"" ~ e.token.text ~ "\", " ~ (e.optionalMixedIntOnLeft ? "true" : "false") ~ ")(" ~ left ~ ", " ~ right ~ ")";
            }
            if (e.inferredType == ValueType.nullType)
                return "(" ~ emitExpr(e.left) ~ (e.token.text == "==" ? " is " : " !is ") ~ emitExpr(e.right) ~ ")";
            if (e.inferredType == ValueType.guidType)
                return "z8_guid_compare!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.inferredType == ValueType.datespanType)
                return "z8_datespan_binary!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (isMap(e.inferredType))
                return "z8_map_union(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (isArray(e.inferredType))
                return "z8_array_union(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.nullableStringLeft)
                return "z8_nullable_string_binary!\"" ~ e.token.text ~ "\"(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            if (e.token.text == "+" && e.inferredType == ValueType.stringType)
                return "z8_string_new(" ~ emitExpr(e.left) ~ " ~ " ~ emitExpr(e.right) ~ ")";
            if ((e.token.text == "/" || e.token.text == "%") && e.inferredType != ValueType.decimalType)
                return (e.token.text == "/" ? "z8_div(" : "z8_mod(") ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            auto op = e.emittedOperator.length ? e.emittedOperator : e.token.text == "+" && e.inferredType == ValueType.stringType ? "~" : e.token.text;
            return "(" ~ emitExpr(e.left) ~ " " ~ op ~ " " ~ emitExpr(e.right) ~ ")";
        case ExprKind.conditional:
            return "(" ~ emitExpr(e.left) ~ " ? " ~ emitExpr(e.right) ~ " : " ~ emitExpr(e.third) ~ ")";
        case ExprKind.elvis:
            if ([ValueType.intType, ValueType.boolType, ValueType.decimalType].canFind(e.inferredType)) return emitExpr(e.left);
            if (isOptionalPrimitive(e.inferredType))
                return (e.optionalElvis ? "z8_optional_elvis_optional(" : "z8_optional_elvis(") ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
            return "z8_elvis!(" ~ dType(e.inferredType, e.objectClass, e.keyObjectClasses) ~ ")(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.right) ~ ")";
    }
}
private struct ControlContext {
    bool enabled;
    ValueType returnType;
    Program returnClass; Program[] returnKeyClasses;
    size_t[] loops;
}

private bool needsControlLowering(Statement s) {
    if (s.kind == StmtKind.tryStmt && s.hasFinally) return true;
    foreach (child; s.children) if (needsControlLowering(child)) return true;
    return false;
}

private string emitLoopBody(Statement loop, ControlContext context) {
    if (!context.enabled) return emitStatement(loop.children[0], context);
    auto id = loop.token.position.offset.to!string;
    auto nested = context;
    nested.loops = context.loops ~ loop.token.position.offset;
    auto signal = "z8_loop_signal_" ~ id;
    return "try " ~ emitStatement(loop.children[0], nested) ~
        "catch (Z8LoopControl " ~ signal ~ ") {\n" ~
        "if (" ~ signal ~ ".loopId != " ~ id ~ ") throw " ~ signal ~ ";\n" ~
        "if (" ~ signal ~ ".continuing) continue;\nbreak;\n}\n";
}

private string emitStatement(Statement s, ControlContext context = ControlContext.init) {
    final switch (s.kind) {
        case StmtKind.block:
            string result = "{\n"; foreach (child; s.children) result ~= emitStatement(child, context); return result ~ "}\n";
        case StmtKind.variable:
        case StmtKind.assignment:
        case StmtKind.expressionStmt: return emitSimple(s) ~ ";\n";
        case StmtKind.returnStmt:
            auto returned = s.expression is null ? "" : emitExpr(s.expression);
            if (s.priorityMethod !is null) returned = "z8_nonnull(" ~ returned ~ ")." ~ methodDName(s.priorityMethod) ~ "()";
            if (s.sqlBoolReturnPriority) returned = "z8_sql_bool_group(" ~ returned ~ ")";
            if (s.sqlIntReturnPriority) returned = "z8_sql_int_group(" ~ returned ~ ")";
            if (s.sqlDecimalReturnPriority) returned = "z8_sql_decimal_group(" ~ returned ~ ")";
            if (s.sqlStringReturnPriority) returned = "z8_sql_string_group(" ~ returned ~ ")";
            if (s.sqlGuidReturnPriority) returned = "z8_sql_guid_group(" ~ returned ~ ")";
            if (s.sqlDateReturnPriority) returned = "z8_sql_date_group(" ~ returned ~ ")";
            if (s.sqlDatespanReturnPriority) returned = "z8_sql_datespan_group(" ~ returned ~ ")";
            if (s.sqlGeometryReturnPriority) returned = "z8_sql_geometry_group(" ~ returned ~ ")";
            if (context.enabled) return s.expression is null ? "throw new Z8ReturnVoid();\n" :
                "throw new Z8Return!(" ~ dStorageType(context.returnType, context.returnClass, context.returnKeyClasses) ~ ")(" ~ returned ~ ");\n";
            return "return" ~ (s.expression is null ? "" : " " ~ returned) ~ ";\n";
        case StmtKind.ifStmt:
            auto result = "if (" ~ emitExpr(s.expression) ~ ") {\n" ~ emitStatement(s.children[0], context) ~ "}\n";
            if (s.children.length == 2) result ~= "else {\n" ~ emitStatement(s.children[1], context) ~ "}\n";
            return result;
        case StmtKind.whileStmt:
            return "while (" ~ emitExpr(s.expression) ~ ") {\n" ~ emitLoopBody(s, context) ~ "}\n";
        case StmtKind.doWhileStmt:
            return "do {\n" ~ emitLoopBody(s, context) ~ "} while (" ~ emitExpr(s.expression) ~ ");\n";
        case StmtKind.forStmt:
            return "for (" ~ (s.initial is null ? "" : emitSimple(s.initial)) ~ "; " ~ emitExpr(s.expression) ~ "; " ~ emitSimple(s.step) ~ ") {\n" ~ emitLoopBody(s, context) ~ "}\n";
        case StmtKind.forEachStmt:
            auto suffix = s.token.position.offset.to!string;
            auto iter = "z8_iter_" ~ suffix, versionName = "z8_version_" ~ suffix, indexName = "z8_index_" ~ suffix;
            return "{\nauto " ~ iter ~ " = " ~ emitReceiver(s.expression) ~ ";\nauto " ~ versionName ~ " = " ~ iter ~ ".z8_version;\n" ~
                "for (long " ~ indexName ~ " = 0; " ~ indexName ~ " != " ~ iter ~ ".z8_size(); ++" ~ indexName ~ ") {\n" ~
                "if (" ~ versionName ~ " != " ~ iter ~ ".z8_version) throw new Exception(\"array modified during iteration\");\n" ~
                dStorageType(s.initial.type, s.initial.objectClass, s.initial.keyObjectClasses) ~ " v_" ~ s.initial.token.text ~ " = " ~ iter ~ ".z8_get(" ~ indexName ~ ");\n" ~
                emitLoopBody(s, context) ~ "}\n}\n";
        case StmtKind.breakStmt: case StmtKind.continueStmt:
            if (context.enabled) return "throw new Z8LoopControl(" ~ context.loops[$-1].to!string ~ ", " ~ (s.kind == StmtKind.continueStmt ? "true" : "false") ~ ");\n";
            return s.kind == StmtKind.breakStmt ? "break;\n" : "continue;\n";
        case StmtKind.throwStmt:
            return "throw " ~ (s.type == ValueType.stringType ? "new Z8Exception(z8_to_utf8(" ~ emitExpr(s.expression) ~ "))" : "z8_nonnull(" ~ emitExpr(s.expression) ~ ")") ~ ";\n";
        case StmtKind.tryStmt:
            auto result = (context.enabled && s.hasFinally && !s.catches.length ? "" : "try ") ~ emitStatement(s.children[0], context);
            if (s.catches.length) {
                auto caught = "z8_caught_" ~ s.token.position.offset.to!string;
                result ~= "catch (Throwable " ~ caught ~ ") {\n" ~
                    (context.enabled ? "if (cast(Z8ControlFlow)" ~ caught ~ " !is null) throw " ~ caught ~ ";\n" : "");
                bool catchesAll;
                foreach (i, clause; s.catches) {
                    if (catchesAll) break;
                    auto condition = clause.type == ValueType.exceptionType ? "true" :
                        "z8_exception_is_object!(" ~ clause.objectClass.emittedName ~ ")(" ~ caught ~ ")";
                    result ~= (i ? "else " : "") ~ "if (" ~ condition ~ ") {\n";
                    if (clause.type == ValueType.exceptionType) {
                        catchesAll = true;
                        result ~= "Throwable v_" ~ clause.name.text ~ " = new Z8Exception(" ~ caught ~ ".msg, " ~ caught ~ ");\n";
                    } else result ~= clause.objectClass.emittedName ~ " v_" ~ clause.name.text ~ " = z8_exception_cast_object!(" ~ clause.objectClass.emittedName ~ ")(" ~ caught ~ ");\n";
                    result ~= emitStatement(s.children[i + 1], context) ~ "}\n";
                }
                if (!catchesAll) result ~= "else throw " ~ caught ~ ";\n";
                result ~= "}\n";
            }
            if (s.hasFinally && context.enabled) {
                auto suffix = s.token.position.offset.to!string;
                auto pending = "z8_pending_" ~ suffix, caught = "z8_finally_caught_" ~ suffix;
                result = "{\nThrowable " ~ pending ~ ";\ntry {\n" ~ result ~ "} catch (Throwable " ~ caught ~ ") { " ~ pending ~ " = " ~ caught ~ "; }\n" ~
                    emitStatement(s.children[$-1], context) ~ "if (" ~ pending ~ " !is null) throw " ~ pending ~ ";\n}\n";
            } else if (s.hasFinally) result ~= "finally " ~ emitStatement(s.children[$-1], context);
            return result;
    }
}
private string emitSimple(Statement s) {
    if (s.kind == StmtKind.variable && s.nestedClass !is null) {
        auto temporary = "z8_nested_" ~ s.token.position.offset.to!string;
        auto creation = "z8_new!(" ~ s.nestedClass.emittedName ~ ")(" ~ (s.hasContainer ? "this" : "") ~ ")";
        if (!s.nestedClass.captures.length)
            return dStorageType(s.type, s.objectClass, s.keyObjectClasses) ~ " v_" ~ s.token.text ~ " = " ~ creation;
        auto result = dStorageType(s.type, s.objectClass, s.keyObjectClasses) ~ " v_" ~ s.token.text ~ " = (() { auto " ~ temporary ~ " = " ~ creation ~ "; ";
        foreach (capture; s.nestedClass.captures)
            result ~= temporary ~ ".z8_capture_" ~ capture.name ~ " = v_" ~ capture.name ~ "; ";
        return result ~ "return " ~ temporary ~ "; })()";
    }
    if (s.kind == StmtKind.variable && s.userOperatorAssignment) {
        auto temporary = "z8_initial_" ~ s.token.position.offset.to!string;
        return dStorageType(s.type, s.objectClass, s.keyObjectClasses) ~ " v_" ~ s.token.text ~ " = (() { auto " ~ temporary ~ " = " ~
            defaultValue(s.type, s.objectClass, s.hasContainer, s.keyObjectClasses) ~ "; z8_nonnull(" ~ temporary ~ ").z8op_assign(" ~
            emitExpr(s.expression) ~ "); return " ~ temporary ~ "; })()";
    }
    if (s.kind == StmtKind.variable)
        return dStorageType(s.type, s.objectClass, s.keyObjectClasses) ~ " v_" ~ s.token.text ~ " = " ~
            (s.expression !is null ? emitExpr(s.expression) : s.type == ValueType.intType ? "z8_optional_wrap(0L)" : s.type == ValueType.boolType ? "z8_optional_wrap(false)" : s.type == ValueType.decimalType ? "z8_optional_wrap(z8_decimal_from_int(0))" : defaultValue(s.type, s.objectClass, s.hasContainer, s.keyObjectClasses));
    if (s.kind == StmtKind.expressionStmt) {
        auto e = s.expression;
        if (e.kind == ExprKind.memberCall && isMap(e.inferredType)) {
            // Preserve the established handling of the ambiguous null-array overload.
            if (e.token.text == "add" && e.arguments.length == 2 &&
                e.arguments[0].kind == ExprKind.nullLiteral && e.arguments[1].kind == ExprKind.nullLiteral)
                return "cast(void)(" ~ emitExpr(e) ~ ")";
            if (e.token.text == "add" && e.arguments.length == 2)
                return "z8_map_add_discard(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.arguments[0]) ~ ", " ~ emitExpr(e.arguments[1]) ~ ")";
            if (e.token.text == "remove" && e.arguments.length == 1)
                return "z8_map_remove_discard(" ~ emitExpr(e.left) ~ ", " ~ emitExpr(e.arguments[0]) ~ ")";
        }
        return "cast(void)(" ~ emitExpr(e) ~ ")";
    }
    assert(s.kind == StmtKind.assignment);
    if (s.userOperatorAssignment)
        return emitReceiver(s.target) ~ ".z8op_assign(" ~ emitExpr(s.expression) ~ ")";
    if (s.userCompoundAssignment)
        return "z8_object_assign(" ~ emitExpr(s.target) ~ ", " ~ emitExpr(s.expression) ~ ")";
    if (s.filePathAssignment) return "z8_file_assign(" ~ emitExpr(s.target) ~ ", " ~ emitExpr(s.expression) ~ ")";
    if (s.dateTickAssignment) return "z8_date_assign(" ~ emitExpr(s.target) ~ ", " ~ emitExpr(s.expression) ~ ")";
    if (s.target.kind == ExprKind.index && isMap(s.target.inferredType) && s.assignmentOperator == "=")
        return "z8_map_add_discard(" ~ emitExpr(s.target.left) ~ ", " ~ emitExpr(s.target.right) ~ ", " ~ emitExpr(s.expression) ~ ")";
    if (s.target.kind == ExprKind.index && isMap(s.target.inferredType))
        return (s.assignmentOperator == "=" ? "z8_invoke!\"z8_add\"(" : "z8_map_entry_compound!\"" ~ s.assignmentOperator[0 .. $-1] ~ "\"(") ~
            emitExpr(s.target.left) ~ ", " ~ emitExpr(s.target.right) ~ ", " ~ emitExpr(s.expression) ~ ")";
    if (s.target.kind == ExprKind.index && s.target.inferredType == ValueType.stringArray)
        return (s.assignmentOperator == "+=" ? "z8_string_array_add_assign(" : "z8_string_array_assign(") ~
            emitExpr(s.target.left) ~ ", " ~ emitExpr(s.target.right) ~ ", " ~ emitExpr(s.expression) ~ ")";
    if (s.target.kind == ExprKind.index && s.target.inferredType == ValueType.selfArray)
        return "z8_object_array_assign(" ~ emitExpr(s.target.left) ~ ", " ~ emitExpr(s.target.right) ~ ", " ~ emitExpr(s.expression) ~ ")";
    if (s.target.kind == ExprKind.index && [ValueType.guidArray, ValueType.fileArray, ValueType.binaryArray, ValueType.datespanArray, ValueType.dateArray, ValueType.geometryArray].canFind(s.target.inferredType))
        return "z8_reference_array_assign(" ~ emitExpr(s.target.left) ~ ", " ~ emitExpr(s.target.right) ~ ", " ~ emitExpr(s.expression) ~ ")";
    if (s.target.kind == ExprKind.index && [ValueType.intArray, ValueType.boolArray, ValueType.decimalArray].canFind(s.target.inferredType))
        return (s.assignmentOperator == "=" ? "z8_primitive_array_assign(" : "z8_primitive_array_compound!\"" ~ s.assignmentOperator[0 .. $-1] ~ "\"(") ~
            emitExpr(s.target.left) ~ ", " ~ emitExpr(s.target.right) ~ ", " ~ emitExpr(s.expression) ~ ")";
    auto name = emitExpr(s.target);
    // The original BL backend evaluates a compound target again to read its
    // old value before evaluating the right operand. Indexed assignment is a
    // z8-d extension: the original Java backend cannot compile that form.
    auto oldValue = s.target.kind == ExprKind.index ? "" : name ~ ", ";
    if (isMap(s.type) && s.assignmentOperator == "+=")
        return "z8_map_add_assign(" ~ name ~ ", " ~ oldValue ~ emitExpr(s.expression) ~ ")";
    if (isArray(s.type) && s.assignmentOperator == "+=")
        return "z8_array_add_assign(" ~ name ~ ", " ~ oldValue ~ emitExpr(s.expression) ~ ")";
    if (s.type == ValueType.intType && s.assignmentOperator != "=")
        return "z8_optional_int_assign!\"" ~ s.assignmentOperator[0 .. $-1] ~ "\"(" ~ name ~ ", " ~ oldValue ~ emitExpr(s.expression) ~ ")";
    if (s.type == ValueType.decimalType && s.assignmentOperator != "=")
        return "z8_optional_decimal_assign!\"" ~ s.assignmentOperator[0 .. $-1] ~ "\"(" ~ name ~ ", " ~ oldValue ~ emitExpr(s.expression) ~ ")";
    if (s.type == ValueType.stringType && s.assignmentOperator == "+=")
        return "z8_string_add_assign(" ~ name ~ ", " ~ oldValue ~ emitExpr(s.expression) ~ ")";
    return name ~ " " ~ s.assignmentOperator ~ " " ~ emitExpr(s.expression);
}
private string defaultValue(ValueType type, Program objectClass = null, bool hasContainer = false, Program[] keyObjectClasses = null) {
    if (type == ValueType.exceptionType) return "new Z8Exception(null)";
    if (type == ValueType.encodingType) return "null";
    if (type == ValueType.sqlBoolType) return "z8_sql_bool_const(false)";
    if (type == ValueType.sqlIntType) return "z8_sql_int_const(0L)";
    if (type == ValueType.sqlDecimalType) return "z8_sql_decimal_const(z8_decimal_from_int(0))";
    if (type == ValueType.sqlStringType) return "z8_sql_string_const(z8_string_new(\"\"w))";
    if (type == ValueType.sqlGuidType) return "z8_sql_guid_const(z8_guid_zero())";
    if (type == ValueType.sqlDateType) return "z8_sql_date_const(z8_date_now())";
    if (type == ValueType.sqlDatespanType) return "z8_sql_datespan_const(new Z8Datespan())";
    if (type == ValueType.sqlBinaryType) return "new Z8SqlBinary()";
    if (type == ValueType.sqlGeometryType) return "z8_sql_geometry_const(new Z8Geometry())";
    if (type == ValueType.sqlPrimaryType) return "new Z8SqlPrimary()";
    if (type == ValueType.ftsType) return "new Z8Fts()";
    if (type == ValueType.ftsQueryType) return "null";
    if (type == ValueType.enumType) return "null";
    if (type == ValueType.primaryType) return "null";
    if (type == ValueType.guidType) return "z8_guid_zero()";
    if (type == ValueType.binaryType) return "new Z8Binary()";
    if (type == ValueType.datespanType) return "new Z8Datespan()";
    if (type == ValueType.dateType) return "z8_date_now()";
    if (type == ValueType.geometryType) return "new Z8Geometry()";
    if (type == ValueType.fileType) return "new Z8File()";
    if (type == ValueType.decimalType) return "z8_decimal_from_int(0)";
    if (type == ValueType.selfType) return (isPrimaryClass(objectClass) ? "z8_new_primary!(" : "z8_new!(") ~ dType(type, objectClass) ~ ")(" ~ (hasContainer && !isPrimaryClass(objectClass) ? "this" : "") ~ ")";
    if (isMap(type)) return "new " ~ dType(type, objectClass, keyObjectClasses) ~ "()";
    if (isArray(type)) return "new " ~ dType(type, objectClass, keyObjectClasses) ~ "()";
    if (type == ValueType.intType) return "0";
    if (type == ValueType.stringType) return `z8_string_new(""w)`;
    assert(type == ValueType.boolType); return "false";
}
private string qualifiedFieldName(Expression expression) {
    if (expression is null) return "";
    if (expression.kind == ExprKind.variable) return expression.token.text;
    if (expression.kind != ExprKind.field) return "";
    auto left = qualifiedFieldName(expression.left);
    return left.length ? left ~ "." ~ expression.token.text : "";
}
private bool referencesField(Expression expression, string name) {
    if (expression is null) return false;
    auto path = qualifiedFieldName(expression);
    if (path.length) return path.startsWith(name);
    if (referencesField(expression.left, name) || referencesField(expression.right, name) || referencesField(expression.third, name)) return true;
    foreach (argument; expression.arguments) if (referencesField(argument, name)) return true;
    return false;
}
private struct ReferenceInitialization {
    string name;
    Expression value;
    Field field;
    Statement member;
}
private ReferenceInitialization[] orderedReferences(Program program) {
    ReferenceInitialization[] references;
    void collect(Program current) {
        if (current.baseClass !is null) collect(current.baseClass);
        if (current.isNative) return;
        ReferenceInitialization[] own;
        foreach (field; current.fields)
            if (!field.isStatic && field.type == ValueType.selfType && !isPrimaryClass(field.objectClass) && field.initializer !is null)
                own ~= ReferenceInitialization(field.name.text, field.initializer, field, null);
        foreach (init; current.memberInitializers)
            if (init.expression !is null && init.type == ValueType.selfType && !isPrimaryClass(init.target.objectClass))
                own ~= ReferenceInitialization(qualifiedFieldName(init.target), init.expression, null, init);
        foreach (initializer; own) {
            auto value = initializer.value;
            if (value.kind != ExprKind.variable && value.kind != ExprKind.field && value.kind != ExprKind.newSelf && value.kind != ExprKind.containerRef) continue;
            ReferenceInitialization[] retained;
            foreach (previous; references)
                if (previous.name != initializer.name && !previous.name.startsWith(initializer.name ~ ".")) retained ~= previous;
            references = retained;
        }
        references ~= own;
    }
    collect(program);
    sort!((a, b) => a.name < b.name, SwapStrategy.stable)(references);
    bool[] checked = new bool[references.length];
    for (size_t index = 0; index < references.length; ++index) {
        if (checked[index]) continue;
        auto right = references[index].value;
        for (size_t i = index + 1; i < references.length; ++i) {
            if (!referencesField(right, references[i].name)) continue;
            auto dependency = references[i];
            auto wasChecked = checked[i];
            for (size_t j = i; j > index; --j) { references[j] = references[j - 1]; checked[j] = checked[j - 1]; }
            references[index] = dependency; checked[index] = wasChecked; ++index;
        }
        checked[index] = true;
    }
    return references;
}

package string emitPrograms(Program[] programs, bool centralNativeRegistry = false) {
    string result = "// Generated by z8-d.\nimport std.conv : to;\nimport z8.runtime;\n\n";
    foreach (program; programs) {
        if (program.isEnum) {
            result ~= "class " ~ program.emittedName ~ " {\n";
            if (program.enumValues.length) {
                result ~= "private __gshared Object z8_enum_monitor;\n";
                foreach (value; program.enumValues) {
                    result ~= "private __gshared " ~ program.emittedName ~ " z8_enum_" ~ value.text ~ ";\n";
                    result ~= "static @property " ~ program.emittedName ~ " e_" ~ value.text ~ "() {\n";
                    result ~= "synchronized (z8_static_class_lock(z8_enum_monitor)) {\n";
                    result ~= "if (z8_enum_" ~ value.text ~ " is null) z8_enum_" ~ value.text ~ " = new " ~ program.emittedName ~ "();\n";
                    result ~= "return z8_enum_" ~ value.text ~ ";\n}\n}\n";
                }
            }
            result ~= "}\n";
            continue;
        }
        result ~= "class " ~ program.emittedName ~ " : " ~ (program.baseClass is null ? (program.baseIsException ? "Z8ExceptionObject" : "Z8Object") : program.baseClass.emittedName) ~ " {\n";
        result ~= "alias Z8Self = " ~ program.emittedName ~ ";\n";
        auto className = program.isNative ? program.nativeName : program.qualifiedName.replace("$", ".").to!wstring;
        result ~= "override wstring z8_class_id() { return " ~ emitRawWStringLiteral(className) ~ "; }\n";
        if (program.isNative) {
            auto nativeName = emitRawWStringLiteral(program.nativeName);
            result ~= "private static Z8Object z8_native_create_instance() { return " ~
                (isPrimaryClass(program) ? "z8_new_primary!Z8Self()" : "z8_new!Z8Self()") ~ "; }\n";
            result ~= (centralNativeRegistry ? "static void z8_register_native_factory() { " : "shared static this() { ") ~
                "z8_native_register_factory(" ~ nativeName ~ ", typeid(Z8Self), &z8_native_create_instance); }\n";
        }
        result ~= "override void z8_ensure_type_initialized() { Z8Self.z8_ensure_static(); }\n";
        if (extendsBuiltinPrimary(program))
            result ~= "override wstring z8_object_string_impl() { return z8_user_primary_string_impl(); }\n";
        else foreach (method; program.methods)
            if (!method.isStatic && method.name.text == "toString" && method.returnType == ValueType.stringType && !method.parameters.length) {
                result ~= "override wstring z8_object_string_impl() { return this.m_toString(); }\n";
                break;
            }
        bool isObjectSubclass;
        for (auto base = program.baseClass; base !is null; base = base.baseClass)
            if (base.isNative && base.nativeName == "org.zenframework.z8.server.runtime.OBJECT"w) isObjectSubclass = true;
        if (isObjectSubclass && !program.isNative) foreach (method; program.methods) {
            if (!method.overrides || method.isStatic) continue;
            if (method.name.text == "getData" && method.parameters.length == 1 &&
                dStorageType(method.parameters[0].type, method.parameters[0].objectClass, method.parameters[0].keyObjectClasses) == "Z8StringMap")
                result ~= "override Z8Object z8_object_get_data(Z8StringMap parameters) { return this.m_getData(parameters); }\n";
            if (method.name.text == "processContentRequest" && method.parameters.length == 2 &&
                dStorageType(method.parameters[0].type, method.parameters[0].objectClass, method.parameters[0].keyObjectClasses) == "Z8StringMap" &&
                dStorageType(method.parameters[1].type, method.parameters[1].objectClass, method.parameters[1].keyObjectClasses) == "Z8Array!Z8File")
                result ~= "override Z8Binary z8_object_process_content(Z8StringMap parameters, Z8Array!Z8File files) { return this.m_processContentRequest(parameters, files); }\n";
        }
        bool isTypedFieldSubclass;
        for (auto base = program.baseClass; base !is null; base = base.baseClass)
            if (base.isNative && (base.nativeName == "org.zenframework.z8.server.base.table.value.IntegerField"w ||
                                  base.nativeName == "org.zenframework.z8.server.base.table.value.StringField"w ||
                                  base.nativeName == "org.zenframework.z8.server.base.table.value.BoolField"w ||
                                  base.nativeName == "org.zenframework.z8.server.base.table.value.DecimalField"w ||
                                  base.nativeName == "org.zenframework.z8.server.base.table.value.GuidField"w ||
                                  base.nativeName == "org.zenframework.z8.server.base.table.value.DatetimeField"w ||
                                  base.nativeName == "org.zenframework.z8.server.base.table.value.DatespanField"w ||
                                  base.nativeName == "org.zenframework.z8.server.base.table.value.BinaryField"w ||
                                  base.nativeName == "org.zenframework.z8.server.base.table.value.GeometryField"w ||
                                  base.nativeName == "org.zenframework.z8.server.base.table.value.TextField"w ||
                                  base.nativeName == "org.zenframework.z8.server.base.table.value.Expression"w))
                isTypedFieldSubclass = true;
        if (isTypedFieldSubclass && !program.isNative) foreach (method; program.methods)
            if (method.overrides && !method.isStatic && method.name.text == "get" && !method.parameters.length &&
                (method.returnType == ValueType.intType || method.returnType == ValueType.stringType ||
                 method.returnType == ValueType.boolType || method.returnType == ValueType.decimalType || method.returnType == ValueType.guidType ||
                 method.returnType == ValueType.dateType || method.returnType == ValueType.datespanType || method.returnType == ValueType.binaryType ||
                 method.returnType == ValueType.geometryType)) {
                result ~= "override Z8Primary z8_field_virtual_get() { return z8_primary_box(this.m_get()); }\n";
                break;
            }
        if (isTypedFieldSubclass && !program.isNative) foreach (method; program.methods)
            if (method.overrides && !method.isStatic && method.name.text == "getDefault" && !method.parameters.length &&
                (method.returnType == ValueType.intType || method.returnType == ValueType.stringType ||
                 method.returnType == ValueType.boolType || method.returnType == ValueType.decimalType || method.returnType == ValueType.guidType ||
                 method.returnType == ValueType.dateType || method.returnType == ValueType.datespanType || method.returnType == ValueType.binaryType ||
                 method.returnType == ValueType.geometryType)) {
                result ~= "override Z8Primary z8_field_virtual_default() { return z8_primary_box(this.m_getDefault()); }\n";
                break;
            }
        if (program.isNative && isTypedFieldSubclass) {
            foreach (method; program.methods) if (method.name.text == "expression" && isSqlType(method.returnType) && !method.parameters.length) {
                result ~= "override Z8SqlPrimary z8_field_virtual_expression() { return this.m_expression(); }\n";
                break;
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.query.Query"w) {
            foreach (method; program.methods) if (["where", "having", "scope"].canFind(method.name.text) &&
                method.returnType == ValueType.sqlBoolType && !method.parameters.length)
                result ~= "override Z8SqlBool z8_query_virtual_" ~ method.name.text ~ "() { return this.m_" ~ method.name.text ~ "(); }\n";
            foreach (method; program.methods) if (method.returnType == ValueType.voidType) {
                if (["onNew", "onReadAction", "beforeRead", "afterRead"].canFind(method.name.text) && !method.parameters.length)
                    result ~= "override void z8_query_virtual_" ~ method.name.text ~ "() { this.m_" ~ method.name.text ~ "(); }\n";
                if (["onCopy", "onCopyAction", "onCreateAction", "onUpdateAction", "onDestroyAction", "beforeCreate", "afterCreate", "beforeUpdate", "afterUpdate", "beforeDestroy", "afterDestroy"].canFind(method.name.text) &&
                    method.parameters.length == 1 && method.parameters[0].type == ValueType.guidType)
                    result ~= "override void z8_query_virtual_" ~ method.name.text ~ "(Z8Guid id) { this.m_" ~ method.name.text ~ "(id); }\n";
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.report.CustomData"w) {
            foreach (method; program.methods) if (!method.parameters.length) {
                if (method.name.text == "count" && method.returnType == ValueType.intType)
                    result ~= "override Z8Optional!long z8_report_custom_virtual_count() { return this.m_count(); }\n";
                if ((method.name.text == "open" || method.name.text == "close") && method.returnType == ValueType.voidType)
                    result ~= "override void z8_report_custom_virtual_" ~ method.name.text ~ "() { this.m_" ~ method.name.text ~ "(); }\n";
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.entity.EntityParser"w) {
            foreach (method; program.methods) if (!method.parameters.length && method.returnObjectClass !is null) {
                if (method.name.text == "read" || method.name.text == "write")
                    result ~= "override Z8Object z8_entity_parser_virtual_" ~ method.name.text ~ "() { return this.m_" ~ method.name.text ~ "(); }\n";
                else if (method.name.text == "newEntity")
                    result ~= "override Z8Object z8_entity_parser_virtual_new() { return this.m_newEntity(); }\n";
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.entity.EntityTable"w) {
            foreach (method; program.methods) {
                if (method.name.text == "newEntity" && method.returnObjectClass !is null) {
                    if (!method.parameters.length)
                        result ~= "override Z8Object z8_entity_table_virtual_new() { return this.m_newEntity(); }\n";
                    else if (method.parameters.length == 1)
                        result ~= "override Z8Object z8_entity_table_virtual_new_values(Z8PrimaryMap values) { return this.m_newEntity(values); }\n";
                }
                if (["beforeCreate", "afterCreate", "beforeUpdate", "afterUpdate", "beforeDestroy", "afterDestroy", "afterRead"].canFind(method.name.text) &&
                    method.returnType == ValueType.voidType && method.parameters.length == 1 && method.parameters[0].objectClass !is null)
                    result ~= "override void z8_entity_table_virtual_" ~ method.name.text ~ "(Z8Object entity) { this.m_" ~ method.name.text ~
                        "(cast(" ~ method.parameters[0].objectClass.emittedName ~ ")entity); }\n";
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.entity.Filter"w) {
            foreach (method; program.methods) if (method.name.text == "accept" && method.returnType == ValueType.boolType &&
                method.parameters.length == 1 && method.parameters[0].objectClass !is null)
                result ~= "override Z8Optional!bool z8_entity_filter_virtual_accept(Z8Object entity) { return this.m_accept(cast(" ~
                    method.parameters[0].objectClass.emittedName ~ ")entity); }\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.entity.Visitor"w) {
            foreach (method; program.methods) if (method.name.text == "visit" && method.returnType == ValueType.voidType &&
                method.parameters.length == 1 && method.parameters[0].objectClass !is null)
                result ~= "override void z8_entity_visitor_virtual_visit(Z8Object entity) { this.m_visit(cast(" ~
                    method.parameters[0].objectClass.emittedName ~ ")entity); }\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.entity.Entity"w) {
            foreach (method; program.methods) if (method.name.text == "copy" && method.returnObjectClass !is null && !method.parameters.length)
                result ~= "override Z8Object z8_entity_virtual_copy() { return this.m_copy(); }\n";
            foreach (method; program.methods) if (method.returnType == ValueType.voidType) {
                if (method.name.text == "onChange" && method.parameters.length == 1 && method.parameters[0].type == ValueType.stringType)
                    result ~= "override void z8_entity_virtual_on_change(wstring key) { this.m_onChange(key); }\n";
                if (!method.parameters.length && ["onRegister", "onCreate", "onDelete"].canFind(method.name.text)) {
                    auto hook = method.name.text == "onRegister" ? "register" : method.name.text == "onCreate" ? "create" : "delete";
                    result ~= "override void z8_entity_virtual_on_" ~ hook ~ "() { this.m_" ~ method.name.text ~ "(); }\n";
                }
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.security.SecurityObject"w) {
            foreach (method; program.methods) if (!method.parameters.length) {
                if (method.name.text == "getType" && method.returnType == ValueType.stringType)
                    result ~= "override wstring z8_security_object_virtual_type() { return this.m_getType(); }\n";
                if (method.name.text == "getName" && method.returnType == ValueType.stringType)
                    result ~= "override wstring z8_security_object_virtual_name() { return this.m_getName(); }\n";
                if (method.name.text == "getId" && method.returnType == ValueType.guidType)
                    result ~= "override Z8Guid z8_security_object_virtual_id() { return this.m_getId(); }\n";
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.security.SecurityLog"w) {
            foreach (method; program.methods) if (method.parameters.length == 1 && method.parameters[0].objectClass !is null) {
                auto eventType = method.parameters[0].objectClass.emittedName;
                if (method.name.text == "acceptEvent" && method.returnType == ValueType.boolType)
                    result ~= "override Z8Optional!bool z8_security_log_virtual_accept(Z8Object event) { return this.m_acceptEvent(cast(" ~ eventType ~ ")event); }\n";
                if (method.name.text == "writeEvent" && method.returnType == ValueType.voidType)
                    result ~= "override void z8_security_log_virtual_write(Z8Object event) { this.m_writeEvent(cast(" ~ eventType ~ ")event); }\n";
                if (method.name.text == "format" && method.returnType == ValueType.stringType &&
                    method.parameters[0].objectClass.nativeName == "org.zenframework.z8.server.base.security.User"w)
                    result ~= "override wstring z8_security_log_virtual_format_user(Z8Object user) { return this.m_format(cast(" ~ eventType ~ ")user); }\n";
                if (method.name.text == "format" && method.returnType == ValueType.stringType &&
                    method.parameters[0].objectClass.nativeName == "org.zenframework.z8.server.base.security.SecurityObject"w)
                    result ~= "override wstring z8_security_log_virtual_format_object(Z8Object object) { return this.m_format(cast(" ~ eventType ~ ")object); }\n";
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.utils.Sorter"w) {
            foreach (method; program.methods) if (method.name.text == "compare" && method.returnType == ValueType.intType &&
                method.parameters.length == 2 && method.parameters[0].objectClass !is null && method.parameters[1].objectClass !is null) {
                result ~= "override Z8Optional!long z8_sorter_virtual_compare(Z8Object left, Z8Object right) { return this.m_compare(cast(" ~
                    method.parameters[0].objectClass.emittedName ~ ")left, cast(" ~ method.parameters[1].objectClass.emittedName ~ ")right); }\n";
                break;
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.Control"w) {
            foreach (method; program.methods) if (method.name.text == "writeMeta" && method.returnType == ValueType.voidType && method.parameters.length == 3 &&
                method.parameters[0].objectClass !is null && method.parameters[1].objectClass !is null && method.parameters[2].objectClass !is null) {
                result ~= "override void z8_control_virtual_write_meta(Z8Object writer, Z8Object query, Z8Object context) { this.m_writeMeta(cast(" ~
                    method.parameters[0].objectClass.emittedName ~ ")writer, cast(" ~ method.parameters[1].objectClass.emittedName ~ ")query, cast(" ~
                    method.parameters[2].objectClass.emittedName ~ ")context); }\n";
                break;
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.action.Action"w) {
            foreach (method; program.methods) if (method.name.text == "execute" && method.returnType == ValueType.voidType && method.parameters.length == 4 &&
                method.parameters[1].objectClass !is null && method.parameters[3].objectClass !is null && method.parameters[2].type == ValueType.guidArray &&
                [ValueType.guidArray, ValueType.guidType].canFind(method.parameters[0].type)) {
                auto many = method.parameters[0].type == ValueType.guidArray;
                result ~= "override void z8_action_virtual_execute_" ~ (many ? "many(Z8Array!Z8Guid" : "one(Z8Guid") ~
                    " records, Z8Object context, Z8Array!Z8Guid selected, Z8Object query) { this.m_execute(records, cast(" ~
                    method.parameters[1].objectClass.emittedName ~ ")context, selected, cast(" ~ method.parameters[3].objectClass.emittedName ~ ")query); }\n";
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.report.Report"w) {
            foreach (method; program.methods) if (!method.isStatic && method.parameters.length == 1 && method.parameters[0].type == ValueType.guidType) {
                if (method.name.text == "prepare" && method.returnType == ValueType.voidType)
                    result ~= "override void z8_report_virtual_prepare(Z8Guid record) { this.m_prepare(record); }\n";
                if (method.name.text == "execute" && method.returnType == ValueType.fileType)
                    result ~= "override Z8File z8_report_virtual_execute(Z8Guid record) { return this.m_execute(record); }\n";
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.Executable"w) {
            foreach (method; program.methods) if (method.name.text == "execute" && !method.isStatic && method.returnType == ValueType.voidType) {
                if (!method.parameters.length)
                    result ~= "override void z8_executable_virtual_execute() { this.m_execute(); }\n";
                else if (method.parameters.length == 1 && method.parameters[0].type == ValueType.selfArray)
                    result ~= "override void z8_executable_virtual_execute_parameters() { this.m_execute(this.f_parameters); }\n";
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.db.generator.SchemaGenerator"w) {
            result ~= "override void z8_executable_virtual_execute() { z8_schema_generator_require_admin(this); super.z8_executable_virtual_execute(); }\n";
            foreach (method; program.baseClass.methods) if (method.name.text == "execute" && method.parameters.length == 1 && method.parameters[0].type == ValueType.selfArray) {
                auto parameter = method.parameters[0];
                result ~= "override void m_execute(" ~ dStorageType(parameter.type, parameter.objectClass, parameter.keyObjectClasses) ~
                    " parameters) { z8_schema_generator_execute(this); }\n";
                break;
            }
            result ~= "override void z8_schema_generator_virtual_before_start() { this.m_beforeStart(); }\n";
            result ~= "override void z8_schema_generator_virtual_after_finish() { this.m_afterFinish(); }\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.security.User"w) {
            foreach (method; program.methods) if (!method.isStatic) {
                if (method.name.text == "onBeforeLoad" && method.returnType == ValueType.voidType && method.parameters.length == 1 && method.parameters[0].type == ValueType.stringType)
                    result ~= "override void z8_user_virtual_on_before_load(wstring login) { this.m_onBeforeLoad(login); }\n";
                else if (method.name.text == "authenticate" && method.returnType == ValueType.boolType && method.parameters.length == 1 && method.parameters[0].type == ValueType.stringType)
                    result ~= "override Z8Optional!bool z8_user_virtual_authenticate(wstring password) { return this.m_authenticate(password); }\n";
                else if (method.name.text == "onLoad" && method.returnType == ValueType.voidType && !method.parameters.length)
                    result ~= "override void z8_user_virtual_on_load() { this.m_onLoad(); }\n";
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Users"w) {
            foreach (method; program.methods) if (!method.isStatic && method.name.text == "getParameters" && method.returnType == ValueType.boolType) {
                if (method.parameters.length == 3 && method.parameters[0].type == ValueType.guidType && method.parameters[1].type == ValueType.stringType)
                    result ~= "override Z8Optional!bool z8_users_virtual_parameters_legacy(Z8Guid id, wstring login, Z8PrimaryMap parameters) { return this.m_getParameters(id, login, parameters); }\n";
                else if (method.parameters.length == 2 && method.parameters[0].objectClass !is null)
                    result ~= "override Z8Optional!bool z8_users_virtual_parameters(Z8Object login, Z8PrimaryMap parameters) { return this.m_getParameters(cast(" ~ method.parameters[0].objectClass.emittedName ~ ")login, parameters); }\n";
            }
        }
        if (extendsBuiltinPrimary(program)) {
            if (program.isNative) {
                auto stringBinding = emitRawWStringLiteral(program.nativeName ~ ".m_toString"w);
                auto hashBinding = emitRawWStringLiteral(program.nativeName ~ ".m_hashCode"w);
                result ~= "override wstring z8_user_primary_string_impl() { return z8_native_call!(wstring)(" ~ stringBinding ~ ", this); }\n";
                result ~= "override long z8_user_primary_hash_impl() { return cast(int)z8_optional_require(z8_native_call!(Z8Optional!long)(" ~ hashBinding ~ ", this)); }\n";
            }
        }
        if (program.isNative && isPrimaryClass(program)) {
            auto equalsBinding = emitRawWStringLiteral(program.nativeName ~ ".m_equals"w);
            result ~= "override bool z8_user_primary_equals_impl(Z8Object other) { bool value; " ~
                "if (z8_native_try_call!(bool)(" ~ equalsBinding ~ ", value, this, other)) return value; " ~
                "return super.z8_user_primary_equals_impl(other); }\n";
            if (!extendsBuiltinPrimary(program)) {
                auto hashBinding = emitRawWStringLiteral(program.nativeName ~ ".m_hashCode"w);
                result ~= "override long z8_user_primary_hash_impl() { Z8Optional!long value; " ~
                    "if (z8_native_try_call!(Z8Optional!long)(" ~ hashBinding ~ ", value, this)) return cast(int)z8_optional_require(value); " ~
                    "return super.z8_user_primary_hash_impl(); }\n";
            }
        }
        if (program.attributes.length) {
            result ~= "override void z8_init_type_attributes() {\nsuper.z8_init_type_attributes();\n";
            foreach (attribute; program.attributes)
                result ~= "this.z8_set_attribute(" ~ emitWStringLiteral(attribute.name.text.to!wstring) ~ ", " ~
                    emitAttributeValue(attribute) ~ ");\n";
            result ~= "}\n";
        }
        bool hasRecords;
        foreach (record; program.fields) if (record.isRecord) hasRecords = true;
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.UserRoles"w) hasRecords = true;
        if (program.isNative && ["org.zenframework.z8.server.base.table.system.Entries"w,
            "org.zenframework.z8.server.base.table.system.UserEntries"w,
            "org.zenframework.z8.server.base.table.system.Settings"w].canFind(program.nativeName)) hasRecords = true;
        if (hasRecords) {
            result ~= "override void z8_init_static_records() {\nsuper.z8_init_static_records();\n";
            if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Users"w)
                result ~= "z8_users_initialize_static_records(this);\n";
            else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Roles"w)
                result ~= "z8_roles_initialize_static_records(this);\n";
            else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.UserRoles"w)
                result ~= "z8_user_roles_initialize_static_records(this);\n";
            else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Entries"w)
                result ~= "z8_system_entries_initialize_static_records(this);\n";
            else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.UserEntries"w)
                result ~= "z8_user_entries_initialize_static_records(this);\n";
            else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Settings"w)
                result ~= "z8_settings_initialize_static_records(this);\n";
            else foreach (record; program.fields) if (record.isRecord && record.recordAttributes.length) {
                    string[] values;
                    foreach (attribute; record.recordAttributes)
                        values ~= "Z8StaticRecordValue(z8_nonnull(this.f_" ~ attribute.recordField.name.text ~
                            "), z8_primary_box(" ~ emitExpr(attribute.recordExpression) ~ "))";
                    result ~= "z8_add_static_record(" ~ emitExpr(record.initializer) ~ ", [" ~ values.join(", ") ~ "]);\n";
                }
            result ~= "}\n";
        }
        foreach (capture; program.captures)
            result ~= dStorageType(capture.type, capture.objectClass, capture.keyObjectClasses) ~ " z8_capture_" ~ capture.name ~ ";\n";
        foreach (field; program.fields) {
            auto storageType = dStorageType(field.type, field.objectClass, field.keyObjectClasses);
            if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.value.Field"w &&
                field.name.text == "aggregation" && !field.isStatic && field.type == ValueType.enumType && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_aggregation() { return z8_field_aggregation_ref!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.value.Field"w &&
                field.name.text == "sortDirection" && !field.isStatic && field.type == ValueType.enumType && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_sortDirection() { return z8_field_sort_ref!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.value.Field"w &&
                ["arrayOrderBy", "usedFields", "columns"].canFind(field.name.text) && !field.isStatic && field.type == ValueType.selfArray && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_" ~ field.name.text ~ "() { return z8_field_array_ref!(" ~
                    field.objectClass.emittedName ~ ", \"" ~ field.name.text ~ "\")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.query.Query"w &&
                !field.isStatic && field.type == ValueType.selfArray && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_" ~ field.name.text ~ "() { return z8_query_array_ref!(" ~
                    field.objectClass.emittedName ~ ", \"" ~ field.name.text ~ "\")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.Control"w &&
                field.name.text == "dependencies" && !field.isStatic && field.type == ValueType.selfArray && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_dependencies() { return z8_control_dependencies_ref!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.Section"w &&
                field.name.text == "controls" && !field.isStatic && field.type == ValueType.selfArray && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_controls() { return z8_section_controls_ref!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative && ["org.zenframework.z8.server.base.form.report.Report"w,
                       "org.zenframework.z8.server.base.form.report.Range"w].canFind(program.nativeName) &&
                field.name.text == "ranges" && !field.isStatic && field.type == ValueType.selfArray && field.objectClass !is null) {
                auto helper = program.nativeName == "org.zenframework.z8.server.base.form.report.Report"w ? "z8_report_ranges_ref" : "z8_report_range_ranges_ref";
                result ~= "@property ref " ~ storageType ~ " f_ranges() { return " ~ helper ~ "!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.TabControl"w &&
                field.name.text == "tabs" && !field.isStatic && field.type == ValueType.selfArray && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_tabs() { return z8_tab_control_tabs_ref!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.ActionGroup"w &&
                field.name.text == "actions" && !field.isStatic && field.type == ValueType.selfArray && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_actions() { return z8_action_group_actions_ref!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.Listbox"w &&
                ["columns", "sortFields", "actions"].canFind(field.name.text) && !field.isStatic && field.type == ValueType.selfArray && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_" ~ field.name.text ~ "() { return z8_listbox_array_ref!(" ~
                    field.objectClass.emittedName ~ ", \"" ~ field.name.text ~ "\")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.Selector"w &&
                ["columns", "sortFields"].canFind(field.name.text) && !field.isStatic && field.type == ValueType.selfArray && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_" ~ field.name.text ~ "() { return z8_selector_array_ref!(" ~
                    field.objectClass.emittedName ~ ", \"" ~ field.name.text ~ "\")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.Selector"w &&
                ["inFields", "outFields"].canFind(field.name.text) && !field.isStatic && isMap(field.type)) {
                result ~= "@property ref " ~ storageType ~ " f_" ~ field.name.text ~ "() { return z8_selector_map_ref!(" ~
                    storageType ~ ", \"" ~ field.name.text ~ "\")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.action.Action"w &&
                field.name.text == "parameters" && !field.isStatic && field.type == ValueType.selfArray && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_parameters() { return z8_action_parameters_ref!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.form.action.Action"w &&
                field.name.text == "type" && !field.isStatic && field.type == ValueType.enumType && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_type() { return z8_action_type_ref!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.query.Query"w &&
                field.name.text == "readLock" && !field.isStatic && field.type == ValueType.enumType && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_readLock() { return z8_query_lock_ref!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative && ["org.zenframework.z8.server.base.table.value.Link"w,
                "org.zenframework.z8.server.base.table.value.Join"w].canFind(program.nativeName) &&
                field.name.text == "joinType" && !field.isStatic && field.type == ValueType.enumType && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_joinType() { return z8_link_join_ref!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative && program.nativeName == "org.zenframework.z8.server.runtime.OBJECT"w &&
                field.name.text == "objects" && !field.isStatic && field.isAuto && field.objectClass !is null) {
                result ~= "@property ref " ~ storageType ~ " f_objects() { return z8_object_members_field!(" ~
                    field.objectClass.emittedName ~ ")(this); }\n";
            } else if (program.isNative) {
                auto binding = emitRawWStringLiteral(program.nativeName ~ ".f_"w ~ field.name.text.to!wstring);
                result ~= (field.isStatic ? "static " : "") ~ "@property ref " ~ storageType ~ " f_" ~ field.name.text ~ "() { " ~
                    (field.isStatic ? "z8_ensure_static(); " : "") ~ "return z8_native_field!(" ~ storageType ~ ")(" ~ binding ~
                    (field.isStatic ? "" : ", this") ~ "); }\n";
            } else if (field.isStatic) {
                result ~= "private __gshared " ~ storageType ~ " z8_static_storage_" ~ field.name.text ~ ";\n";
                result ~= "static @property ref " ~ storageType ~ " f_" ~ field.name.text ~ "() { z8_ensure_static(); return z8_static_storage_" ~ field.name.text ~ "; }\n";
            } else result ~= storageType ~ " f_" ~ field.name.text ~ ";\n";
        }
        result ~= "override void z8_allocate_fields() {\nsuper.z8_allocate_fields();\n";
        if (program.isNative) {
            auto binding = emitRawWStringLiteral(program.nativeName ~ ".m_new"w);
            result ~= "z8_native_try_call_void(" ~ binding ~ ", this);\n";
        }
        foreach (field; program.fields) if (!program.isNative && !field.isStatic && (field.initializer is null || field.userOperatorAssignment)) {
            auto initial = field.nestedClass !is null ? "z8_new!(" ~ field.nestedClass.emittedName ~ ")(this)" :
                field.type == ValueType.intType ? "z8_optional_wrap(0L)" :
                field.type == ValueType.boolType ? "z8_optional_wrap(false)" :
                field.type == ValueType.decimalType ? "z8_optional_wrap(z8_decimal_from_int(0))" : defaultValue(field.type, field.objectClass, true, field.keyObjectClasses);
            result ~= "this.f_" ~ field.name.text ~ " = " ~ initial ~ ";\n";
        }
        foreach (specialization; program.memberSpecializations) if (!program.isNative) {
            result ~= "this.f_" ~ specialization.specializedName.text ~ " = z8_new!(" ~ specialization.emittedName ~ ")(this);\n";
            result ~= "this.f_" ~ specialization.specializedName.text ~ ".z8_set_index(" ~
                emitRawWStringLiteral(specialization.specializedName.text.to!wstring) ~ ");\n";
        }
        result ~= "}\noverride void z8_init_references() {\n";
        foreach (reference; orderedReferences(program)) {
            if (reference.member !is null) result ~= emitSimple(reference.member) ~ ";\n";
            else if (reference.field.userOperatorAssignment)
                result ~= "z8_nonnull(this.f_" ~ reference.field.name.text ~ ", -1).z8op_assign(" ~ emitExpr(reference.value) ~ ");\n";
            else result ~= "this.f_" ~ reference.field.name.text ~ " = " ~ emitExpr(reference.value) ~ ";\n";
        }
        result ~= "}\n";
        string autoInitializers;
        foreach (field; program.fields) if (!program.isNative && !isPrimaryClass(program) && !field.isStatic && field.type == ValueType.selfType) {
            for (auto owner = program; owner !is null; owner = owner.baseClass) {
                foreach (array; owner.fields) if (array.isAuto) {
                    for (auto fieldClass = field.objectClass; fieldClass !is null; fieldClass = fieldClass.baseClass) {
                        if (fieldClass is array.objectClass) {
                            autoInitializers ~= "z8_nonnull(this.f_" ~ array.name.text ~ ").z8_add(this.f_" ~ field.name.text ~ ");\n";
                            break;
                        }
                    }
                }
            }
        }
        if (autoInitializers.length)
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n" ~ autoInitializers ~ "}\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.Table"w) {
            bool hasMembers;
            for (auto base = program.baseClass; base !is null; base = base.baseClass)
                foreach (field; base.fields) if (field.name.text == "objects" && field.isAuto) hasMembers = true;
            if (hasMembers) {
                result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
                foreach (name; ["recordId", "createdAt", "modifiedAt", "createdBy", "modifiedBy", "lock"])
                    result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
                result ~= "}\n";
            }
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.TreeTable"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["parentId", "path", "parent1", "parent2", "parent3", "parent4", "parent5", "parent6"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Roles"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["name", "description", "read", "write", "create", "copy", "destroy", "execute"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Users"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["name", "description", "password", "firstName", "middleName", "lastName", "phone", "email", "company", "position", "banned", "bannedUntil", "changePassword", "settings"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "z8_users_add_hidden_members(this, this.f_objects());\nthis.f_objects().z8_add(this.f_failedAuthCount());\n}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Sequences"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["description", "key", "value"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Jobs"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["name", "classId"]) result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.ScheduledJobs"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["description", "job", "user", "cron", "lastStart", "lastFinish", "nextStart", "active", "logErrorsOnly", "jobs", "users"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.ScheduledJobLogs"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["description", "scheduledJob", "start", "finish", "errors", "file", "fileSize", "scheduledJobs"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Files"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["name", "data", "path", "size", "time", "lastModified", "location"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Settings"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["name", "description", "value"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Tables"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["name", "description", "classId", "displayName"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Requests"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["name", "classId"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Entries"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["name", "classId"]) result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Fields"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["name", "description", "classId", "table", "displayName", "type", "position", "tables"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.RoleTableAccess"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["role", "table", "read", "write", "create", "copy", "destroy", "roles", "tables"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.RoleFieldAccess"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["role", "field", "read", "write", "roles", "fields"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.RoleRequestAccess"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["role", "request", "execute", "roles", "requests"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.UserRoles"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["user", "role", "users", "roles"])
                result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.UserEntries"w) {
            result ~= "override void z8_init_members() {\nsuper.z8_init_members();\n";
            foreach (name; ["user", "entry", "position", "users", "entries"]) result ~= "this.f_objects().z8_add(this.f_" ~ name ~ "());\n";
            result ~= "}\n";
        }
        result ~= "override void z8_init_values() {\nsuper.z8_init_values();\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.db.generator.SchemaGenerator"w)
            result ~= "z8_schema_generator_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.TreeTable"w)
            result ~= "z8_tree_table_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Roles"w)
            result ~= "z8_roles_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Users"w)
            result ~= "z8_users_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Sequences"w)
            result ~= "z8_sequences_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Jobs"w)
            result ~= "z8_system_jobs_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.ScheduledJobs"w)
            result ~= "z8_scheduled_jobs_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.ScheduledJobLogs"w)
            result ~= "z8_scheduled_job_logs_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Files"w)
            result ~= "z8_system_files_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Tables"w)
            result ~= "z8_system_tables_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Requests"w)
            result ~= "z8_system_requests_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Entries"w)
            result ~= "z8_system_entries_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.Fields"w)
            result ~= "z8_system_fields_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.RoleTableAccess"w)
            result ~= "z8_role_access_configure!(Z8RoleAccessKind.table)(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.RoleFieldAccess"w)
            result ~= "z8_role_access_configure!(Z8RoleAccessKind.field)(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.RoleRequestAccess"w)
            result ~= "z8_role_access_configure!(Z8RoleAccessKind.request)(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.UserRoles"w)
            result ~= "z8_user_roles_configure(this);\n";
        if (program.isNative && program.nativeName == "org.zenframework.z8.server.base.table.system.UserEntries"w)
            result ~= "z8_user_entries_configure(this);\n";
        // TypeBody.rearrangeMembers puts declarations before standalone member initializers.
        foreach (field; program.fields) {
            if (field.isStatic || program.isNative) continue;
            if (field.type == ValueType.selfType && !isPrimaryClass(field.objectClass))
                result ~= "if (this.f_" ~ field.name.text ~ " is null) throw new Exception(\"null object field initializer\");\n";
            else if (field.userOperatorAssignment)
                result ~= "z8_nonnull(this.f_" ~ field.name.text ~ ").z8op_assign(" ~ emitExpr(field.initializer) ~ ");\n";
            else if (field.initializer !is null)
                result ~= "this.f_" ~ field.name.text ~ " = " ~ emitExpr(field.initializer) ~ ";\n";
            foreach (attribute; field.attributes)
                result ~= "this.f_" ~ field.name.text ~ ".z8_set_attribute(" ~ emitWStringLiteral(attribute.name.text.to!wstring) ~ ", " ~
                    emitAttributeValue(attribute) ~ ");\n";
            if (field.type == ValueType.selfType && !isPrimaryClass(field.objectClass))
                result ~= "this.f_" ~ field.name.text ~ ".z8_set_index(" ~ emitRawWStringLiteral(field.name.text.to!wstring) ~ ");\n";
        }
        foreach (init; program.memberInitializers) if (!program.isNative) {
            if (init.expression !is null && (init.type != ValueType.selfType || isPrimaryClass(init.target.objectClass))) result ~= emitSimple(init) ~ ";\n";
            foreach (attribute; init.attributes)
                result ~= emitExpr(init.attributeTarget) ~ ".z8_set_attribute(" ~ emitWStringLiteral(attribute.name.text.to!wstring) ~ ", " ~
                    emitAttributeValue(attribute) ~ ");\n";
        }
        result ~= "}\n";
        foreach (method; program.methods) if (!isPrimaryClass(program) && method.name.text == "constructor") {
            result ~= "override void z8_call_constructor() { this.m_constructor(); }\n";
            break;
        }
        result ~= "private __gshared int z8_static_state;\nprivate __gshared Throwable z8_static_failure;\nprivate __gshared Object z8_static_monitor;\n";
        result ~= "static void z8_ensure_static() {\nsynchronized (z8_static_class_lock(z8_static_monitor)) {\n";
        result ~= "if (z8_static_state == 2 || z8_static_state == 1) return;\n";
        result ~= "if (z8_static_state == 3) throw z8_static_failure;\n";
        result ~= "z8_static_state = 1;\ntry {\n";
        if (program.baseClass !is null) result ~= program.baseClass.emittedName ~ ".z8_ensure_static();\n";
        // Z8 first allocates default values for all static declarations, then
        // executes explicit initializers in declaration order.
        foreach (field; program.fields) if (!program.isNative && field.isStatic && field.initializer is null)
            result ~= "z8_static_storage_" ~ field.name.text ~ " = " ~ (field.type == ValueType.intType ? "z8_optional_wrap(0L)" : field.type == ValueType.boolType ? "z8_optional_wrap(false)" : field.type == ValueType.decimalType ? "z8_optional_wrap(z8_decimal_from_int(0))" : defaultValue(field.type, field.objectClass, false, field.keyObjectClasses)) ~ ";\n";
        foreach (field; program.fields) if (!program.isNative && field.isStatic && field.initializer !is null)
            result ~= "z8_static_storage_" ~ field.name.text ~ " = " ~ emitExpr(field.initializer) ~ ";\n";
        result ~= "z8_static_state = 2;\n} catch (Throwable failure) { z8_static_failure = failure; z8_static_state = 3; throw failure; }\n}\n}\n";
        foreach (m; program.methods) {
            if (program.baseClass !is null) {
                bool hasInheritedName;
                for (auto base = program.baseClass; base !is null; base = base.baseClass)
                    foreach (candidate; base.methods) if (candidate.name.text == m.name.text && !candidate.isStatic) {
                        hasInheritedName = true;
                    }
                bool firstName = true;
                foreach (earlier; program.methods) { if (earlier is m) break; if (earlier.name.text == m.name.text) firstName = false; }
                if (firstName && hasInheritedName)
                    result ~= "alias " ~ methodDName(m) ~ " = " ~ program.baseClass.emittedName ~ "." ~ methodDName(m) ~ ";\n";
            }
            string[] params;
            foreach (p; m.parameters) params ~= dStorageType(p.type, p.objectClass, p.keyObjectClasses) ~ " v_" ~ p.name.text;
            bool hasIntParameter;
            foreach (p; m.parameters) if (p.type == ValueType.intType || p.type == ValueType.boolType || p.type == ValueType.decimalType) hasIntParameter = true;
            if (hasIntParameter && !m.overrides) {
                string[] nativeParams, nativeArgs;
                foreach (p; m.parameters) {
                    nativeParams ~= dType(p.type, p.objectClass, p.keyObjectClasses) ~ " v_" ~ p.name.text;
                    nativeArgs ~= (p.type == ValueType.intType || p.type == ValueType.boolType || p.type == ValueType.decimalType) ? "z8_optional_wrap(v_" ~ p.name.text ~ ")" : "v_" ~ p.name.text;
                }
                result ~= (m.isStatic ? "static " : "final ") ~ dStorageType(m.returnType, m.returnObjectClass, m.returnKeyObjectClasses) ~ " " ~ methodDName(m) ~ "(" ~ nativeParams.join(", ") ~ ") { " ~
                    (m.returnType == ValueType.voidType ? "" : "return ") ~ methodDName(m) ~ "(" ~ nativeArgs.join(", ") ~ "); }\n";
            }
            auto modifiers = m.isStatic ? "static " : m.overrides ? "override " : m.isVirtual ? "" : "final ";
            string body;
            if (program.isNative) {
                string[] arguments;
                if (!m.isStatic) arguments ~= "this";
                foreach (p; m.parameters) arguments ~= "v_" ~ p.name.text;
                auto bindingName = methodDName(m).to!wstring;
                if (program.nativeName == "org.zenframework.z8.server.base.entity.Entity"w && m.name.text == "set" &&
                    m.parameters.length == 2 && m.parameters[1].objectClass !is null) {
                    auto nativeType = m.parameters[1].objectClass.nativeName;
                    if (nativeType == "org.zenframework.z8.server.base.entity.Entity"w) bindingName = "m_set_entity"w;
                    else if (nativeType == "org.zenframework.z8.server.base.json.parser.JsonObject"w) bindingName = "m_set_json_object"w;
                    else if (nativeType == "org.zenframework.z8.server.base.json.parser.JsonArray"w) bindingName = "m_set_json_array"w;
                }
                if (program.nativeName == "org.zenframework.z8.server.base.form.report.DataSource"w && m.operatorSymbol == "=" &&
                    m.parameters.length == 1 && m.parameters[0].objectClass !is null) {
                    auto nativeType = m.parameters[0].objectClass.nativeName;
                    if (nativeType == "org.zenframework.z8.server.base.query.Query"w) bindingName = "z8op_assign_query"w;
                    else if (nativeType == "org.zenframework.z8.server.base.json.parser.JsonArray"w) bindingName = "z8op_assign_json"w;
                    else if (nativeType == "org.zenframework.z8.server.base.form.report.CustomData"w) bindingName = "z8op_assign_custom"w;
                    else bindingName = "z8op_assign_object"w;
                }
                auto binding = emitRawWStringLiteral(program.nativeName ~ "."w ~ bindingName);
                auto call = "z8_native_call!(" ~ dStorageType(m.returnType, m.returnObjectClass, m.returnKeyObjectClasses) ~ ")(" ~ binding ~
                    (arguments.length ? ", " ~ arguments.join(", ") : "") ~ ")";
                if (program.nativeName == "org.zenframework.z8.server.base.entity.Registry"w && m.name.text == "findEntities" && m.parameters.length == 1)
                    call = "z8_entity_registry_find_typed!(" ~ dStorageType(m.returnType, m.returnObjectClass, m.returnKeyObjectClasses) ~ ")(this, v_" ~ m.parameters[0].name.text ~ ")";
                if (program.nativeName == "org.zenframework.z8.server.base.entity.EntityTable"w && m.name.text == "getEntities" && !m.parameters.length)
                    call = "z8_entity_table_get_entities_typed!(" ~ dStorageType(m.returnType, m.returnObjectClass, m.returnKeyObjectClasses) ~ ")(this)";
                if (program.nativeName == "org.zenframework.z8.server.base.table.value.Field"w &&
                    m.name.text == "getType" && !m.isStatic && m.parameters.length == 0 &&
                    m.returnType == ValueType.enumType && m.returnObjectClass !is null)
                    call = "z8_field_type!(" ~ m.returnObjectClass.emittedName ~ ")(this)";
                if (program.nativeName == "org.zenframework.z8.server.base.form.action.Parameter"w &&
                    m.name.text == "create" && m.isStatic && m.parameters.length >= 2 &&
                    m.parameters[1].type == ValueType.enumType && m.returnObjectClass !is null) {
                    auto visible = m.parameters.length == 3 ? "v_" ~ m.parameters[2].name.text : "z8_optional_wrap(true)";
                    call = "z8_parameter_create_type!(" ~ m.returnObjectClass.emittedName ~ ")(v_" ~
                        m.parameters[0].name.text ~ ", v_" ~ m.parameters[1].name.text ~ ", " ~ visible ~ ")";
                }
                body = "{\n" ~ (m.returnType == ValueType.voidType ? "" : "return ") ~ call ~ ";\n}\n";
            } else {
                ControlContext context;
                context.enabled = needsControlLowering(m.body);
                context.returnType = m.returnType;
                context.returnClass = m.returnObjectClass;
                context.returnKeyClasses = m.returnKeyObjectClasses;
                body = emitStatement(m.body, context);
                if (context.enabled) {
                    auto returnSignal = m.returnType == ValueType.voidType ? "Z8ReturnVoid" : "Z8Return!(" ~ dStorageType(m.returnType, m.returnObjectClass, m.returnKeyObjectClasses) ~ ")";
                    body = "{\ntry " ~ body ~ "catch (" ~ returnSignal ~ " z8_return) { " ~
                        (m.returnType == ValueType.voidType ? "return;" : "return z8_return.value;") ~ " }\n" ~
                        (m.returnType == ValueType.voidType ? "" : "assert(0, \"unreachable BL method exit\");\n") ~ "}\n";
                }
            }
            if (m.isStatic) body = "{\nz8_ensure_static();\n" ~ body[1 .. $];
            result ~= modifiers ~ dStorageType(m.returnType, m.returnObjectClass, m.returnKeyObjectClasses) ~ " " ~ methodDName(m) ~ "(" ~ params.join(", ") ~ ")\n" ~ body;
        }
        result ~= "}\n";
    }
    return formatDSource(result);
}

private enum dModuleKeywords = ["abstract", "alias", "align", "asm", "assert", "auto", "body", "bool", "break", "byte",
    "case", "cast", "catch", "cdouble", "cent", "cfloat", "char", "class", "const", "continue", "creal", "dchar",
    "debug", "default", "delegate", "delete", "deprecated", "do", "double", "else", "enum", "export", "extern",
    "false", "final", "finally", "float", "for", "foreach", "foreach_reverse", "function", "goto", "idouble", "if",
    "ifloat", "immutable", "import", "in", "inout", "int", "interface", "invariant", "ireal", "is", "lazy", "long",
    "macro", "mixin", "module", "new", "nothrow", "null", "out", "override", "package", "pragma", "private",
    "protected", "public", "pure", "real", "ref", "return", "scope", "shared", "short", "static", "struct", "super",
    "switch", "synchronized", "template", "this", "throw", "true", "try", "typeid", "typeof", "ubyte", "ucent",
    "uint", "ulong", "union", "unittest", "ushort", "version", "void", "wchar", "while", "with"];

private string escapedModuleSegment(string part) {
    string result = "_z8_";
    foreach (ubyte c; part) result ~= format("%02X", c);
    return result;
}
private bool windowsDeviceName(string part) {
    import std.uni : toUpper;
    auto name = part.toUpper;
    if (["CON", "PRN", "AUX", "NUL"].canFind(name)) return true;
    if (name.length < 4 || (name[0 .. 3] != "COM" && name[0 .. 3] != "LPT")) return false;
    auto suffix = name[3 .. $];
    return (suffix.length == 1 && suffix[0] >= '1' && suffix[0] <= '9') || ["¹", "²", "³"].canFind(suffix);
}
private string moduleSegment(string part, bool root) {
    import std.uni : toLower, unicode;
    auto lower = part.toLower;
    // Reserve the escape namespace, internal generated modules, and D's __ names.
    auto first = part.to!dstring[0];
    bool needsEscape;
    foreach (dchar c; part) if ((c in unicode.Sc) || (c in unicode.Cf) || (c >= 0x7F && c <= 0x9F)) { needsEscape = true; break; }
    if (needsEscape || (first != '_' && !(first in unicode.L) && !(first in unicode.Nl)) ||
        part.startsWith("__") || lower.startsWith("_z8_") ||
        (root && ["native_registry", "project_registry", "entry"].canFind(lower)))
        return escapedModuleSegment(part);
    if (part.endsWith("_") || dModuleKeywords.canFind(part) || windowsDeviceName(part)) return part ~ "_";
    return part;
}

/// Resolve module segments as a group so names that collide on Windows do not
/// overwrite each other even when their input roots live on different systems.
package string[string] projectModuleNames(Program[] programs) {
    import std.uni : toLower, normalize;
    string portableKey(string value) { return normalize(normalize(value).toLower); }
    string[][string] siblings;
    bool[string] encountered;
    foreach (program; programs) if (program.lexicalOwner is null) {
        string parent;
        foreach (part; program.qualifiedName.split(".")) {
            auto key = parent ~ "\0" ~ part;
            if (!(key in encountered)) { siblings[parent] ~= part; encountered[key] = true; }
            parent = parent.length ? parent ~ "." ~ part : part;
        }
    }
    bool[string] conflicts;
    foreach (parent, children; siblings) {
        size_t[string] counts;
        foreach (part; children) ++counts[portableKey(moduleSegment(part, !parent.length))];
        foreach (part; children) if (counts[portableKey(moduleSegment(part, !parent.length))] > 1)
            conflicts[parent ~ "\0" ~ part] = true;
    }
    string[string] result;
    foreach (program; programs) if (program.lexicalOwner is null) {
        string[] output = ["z8gen"];
        string parent;
        foreach (part; program.qualifiedName.split(".")) {
            auto key = parent ~ "\0" ~ part;
            output ~= key in conflicts ? escapedModuleSegment(part) : moduleSegment(part, !parent.length);
            parent = parent.length ? parent ~ "." ~ part : part;
        }
        result[program.qualifiedName] = output.join(".");
    }
    return result;
}

/// Produce one module per Z8 type, importing only referenced generated types.
package GeneratedModule[] emitProjectModules(Program[] programs, string[string] moduleNames, CompilationOptions options = null) {
    string[string] moduleByClass;
    LibraryType[string] externalBySymbol;
    bool external(Program program) { return options !is null && (program.qualifiedName in options.externalTypes) !is null; }
    Program rootOf(Program program) {
        while (program.lexicalOwner !is null) program = program.lexicalOwner;
        return program;
    }
    Program[][string] groupsByModule;
    foreach (program; programs) {
        auto name = moduleNames[rootOf(program).qualifiedName];
        moduleByClass[program.emittedName] = name;
        if (external(program)) externalBySymbol[program.emittedName] = options.externalTypes[program.qualifiedName];
        else groupsByModule[name] ~= program;
    }
    // Scan UTF-8 identifier bytes; generated short class names can contain
    // Unicode letters and ordinary underscores.
    string[] referencedModules(string body, string ownModule = null) {
        bool identifierByte(ubyte c) { return c >= 128 || c == '_' || (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'); }
        string[] dependencies; bool[string] seen;
        for (size_t i; i < body.length;) {
            if ((i && identifierByte(cast(ubyte)body[i - 1])) || !(body[i .. $].startsWith("Z8_") || body[i .. $].startsWith("Z8q_") || body[i .. $].startsWith("_z8id_"))) { ++i; continue; }
            auto end = i;
            while (end < body.length && identifierByte(cast(ubyte)body[end])) ++end;
            auto dependency = body[i .. end] in moduleByClass;
            if (dependency !is null && *dependency != ownModule) {
                auto externalType = body[i .. end] in externalBySymbol;
                auto declaration = externalType is null ? "import " ~ *dependency ~ ";\n" :
                    "import " ~ *dependency ~ " : " ~ body[i .. end] ~ " = " ~ externalType.symbol ~ ";\n";
                if (!(declaration in seen)) { seen[declaration] = true; dependencies ~= declaration; }
            }
            i = end;
        }
        sort(dependencies);
        return dependencies;
    }
    GeneratedModule[] modules;
    Program[] nativePrograms;
    foreach (program; programs) if (!external(program) && program.isNative && !program.isEnum) nativePrograms ~= program;
    auto prefix = options is null ? "z8gen" : options.modulePrefix;
    auto nativeRegistry = prefix ~ ".native_registry";
    foreach (program; programs) {
        if (program.lexicalOwner !is null || external(program)) continue;
        auto body = emitPrograms(groupsByModule[moduleByClass[program.emittedName]], true);
        auto dependencies = referencedModules(body, moduleByClass[program.emittedName]);
        auto name = moduleByClass[program.emittedName];
        string source = "module " ~ name ~ ";\n\n";
        if (nativePrograms.length) source ~= "import " ~ nativeRegistry ~ ";\n";
        foreach (dependency; dependencies) source ~= dependency;
        if (dependencies.length) source ~= "\n";
        source ~= body;
        // Preserve the previously published generated names for D hosts and
        // clients compiled against the old project emitter.
        foreach (item; groupsByModule[name]) {
            string legacy = "Z8p_";
            foreach (ubyte c; item.qualifiedName) legacy ~= format("%02X", c);
            source ~= "\n// Compatibility with the original z8-d generated identifier.\n" ~
                "alias " ~ legacy ~ " = " ~ item.emittedName ~ ";\n";
        }
        modules ~= GeneratedModule(name, name.replace(".", "/") ~ ".d", program.sourceName, source);
    }
    if (nativePrograms.length) {
        string source = "module " ~ nativeRegistry ~ ";\n\n";
        bool[string] imported;
        foreach (program; nativePrograms) {
            auto name = moduleByClass[program.emittedName];
            if (name in imported) continue;
            imported[name] = true;
            source ~= "import " ~ name ~ ";\n";
        }
        source ~= "\nshared static this() {\n";
        foreach (program; nativePrograms) source ~= program.emittedName ~ ".z8_register_native_factory();\n";
        source ~= "}\nvoid z8_link_native_registry() {}\n";
        modules ~= GeneratedModule(nativeRegistry, nativeRegistry.replace(".", "/") ~ ".d", "", formatDSource(source));
    }
    // StartupCodeLines also registers the directly annotated security log.
    // Keep the generated registry explicit so applications choose when to
    // instantiate classes and connect their runtime services.
    bool directAttribute(Program program, string name) {
        foreach (attribute; program.attributes) if (attribute.name.text == name) return true;
        return false;
    }
    bool inheritedAttribute(Program program, string name) {
        for (auto current = program; current !is null; current = current.baseClass)
            if (directAttribute(current, name)) return true;
        return false;
    }
    TypeAttribute inheritedAttributeValue(Program program, string name) {
        for (auto current = program; current !is null; current = current.baseClass)
            foreach (attribute; current.attributes) if (attribute.name.text == name) return attribute;
        assert(0, "missing inherited attribute");
    }
    Program[] registrations;
    foreach (program; programs) if (!external(program) && program.lexicalOwner is null && !program.isEnum && !isPrimaryClass(program) &&
        (directAttribute(program, "generatable") || inheritedAttribute(program, "request") ||
         directAttribute(program, "job") || directAttribute(program, "entry") || directAttribute(program, "log") ||
         inheritedAttribute(program, "name") || inheritedAttribute(program, "systemTool"))) registrations ~= program;
    if (registrations.length || (options !is null && (options.libraryOutput || options.libraryPrefixes.length))) {
        string body = "void z8_register_project(Z8RuntimeRegistry registry) {\nbool[wstring] visited;\nz8_register_project_tree(registry, visited);\n}\n" ~
            "void z8_register_project_tree(Z8RuntimeRegistry registry, ref bool[wstring] visited) {\nregistry = z8_nonnull(registry);\n";
        if (options !is null && options.libraryOutput)
            body ~= "if (" ~ emitRawWStringLiteral(prefix.to!wstring) ~ " in visited) return;\nvisited[" ~ emitRawWStringLiteral(prefix.to!wstring) ~ "] = true;\n";
        if (options !is null) foreach (i, library; options.libraryPrefixes)
            body ~= "z8_dependency_" ~ i.to!string ~ "(registry, visited);\n";
        if (options !is null && options.libraryOutput) {
            if (nativePrograms.length) body ~= "z8_link_native_registry();\n";
            foreach (program; programs) if (!external(program))
                body ~= "z8_link_generated_class(typeid(" ~ program.emittedName ~ "));\n";
        }
        foreach (program; registrations) {
            auto classId = program.isNative ? program.nativeName : program.qualifiedName.replace("$", ".").to!wstring;
            auto named = inheritedAttribute(program, "name") && !directAttribute(program, "generatable") &&
                !inheritedAttribute(program, "executable");
            auto executable = !directAttribute(program, "generatable") && inheritedAttribute(program, "name") &&
                inheritedAttribute(program, "executable");
            auto needsValue = directAttribute(program, "generatable") || inheritedAttribute(program, "request") ||
                directAttribute(program, "job") || directAttribute(program, "entry") || executable;
            body ~= "{\n";
            if (needsValue) body ~= "auto value = z8_new!(" ~ program.emittedName ~ ")();\n";
            if (directAttribute(program, "generatable"))
                body ~= "auto tableName = value.z8_get_attribute(\"name\"w);\n" ~
                    "if (tableName !is null && tableName.length) registry.registerTable(value);\n";
            if (inheritedAttribute(program, "request"))
                body ~= "auto request = value.z8_get_attribute(\"request\"w);\n" ~
                    "if (request !is null && (!request.length || z8_str_compareNoCase(request, \"true\"w) == 0)) registry.registerRequest(value);\n";
            if (directAttribute(program, "job")) body ~= "registry.registerJob(value);\n";
            if (directAttribute(program, "entry")) body ~= "registry.registerEntry(value);\n";
            if (directAttribute(program, "log"))
                body ~= "registry.registerSecurityLogType(" ~ emitRawWStringLiteral(classId) ~ ", typeid(" ~ program.emittedName ~ "));\n";
            if (inheritedAttribute(program, "systemTool"))
                body ~= "registry.registerSystemToolType(" ~ emitRawWStringLiteral(classId) ~ ", typeid(" ~ program.emittedName ~ "), " ~
                    emitAttributeValue(inheritedAttributeValue(program, "systemTool")) ~ ");\n";
            if (executable)
                body ~= "auto executableName = value.z8_get_attribute(\"name\"w);\n" ~
                    "if (executableName !is null && executableName.length) registry.registerExecutable(value);\n";
            if (named) {
                body ~= "auto namedName = " ~ emitAttributeValue(inheritedAttributeValue(program, "name")) ~ ";\n" ~
                    "if (namedName.length) registry.registerNamedType(namedName, " ~ emitRawWStringLiteral(classId) ~
                    ", typeid(" ~ program.emittedName ~ "));\n";
            }
            body ~= "}\n";
        }
        body ~= "}\n";
        auto imports = referencedModules(body);
        auto registryModule = prefix ~ ".project_registry";
        string source = "module " ~ registryModule ~ ";\n\nimport z8.runtime;\n";
        if (options !is null && options.libraryOutput && nativePrograms.length) source ~= "import " ~ nativeRegistry ~ " : z8_link_native_registry;\n";
        if (options !is null) foreach (i, library; options.libraryPrefixes)
            source ~= "import " ~ library ~ ".project_registry : z8_dependency_" ~ i.to!string ~ " = z8_register_project_tree;\n";
        foreach (name; imports) source ~= name;
        source ~= "\n" ~ body;
        modules ~= GeneratedModule(registryModule, registryModule.replace(".", "/") ~ ".d", "", formatDSource(source));
    }
    return modules;
}
