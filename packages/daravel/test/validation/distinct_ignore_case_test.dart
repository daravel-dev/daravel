import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `distinct:ignore_case` as Laravel 13 decides it
/// (`src/Illuminate/Validation/Concerns/ValidatesAttributes.php`, read at
/// the tag v13.40.0, lines 923-932):
///
/// ```php
/// if (in_array('ignore_case', $parameters) && is_string($value) && mb_check_encoding($value, 'UTF-8')) {
///     return empty(preg_grep('/^'.preg_quote($value, '/').'$/iu', $data));
/// }
///
/// return ! in_array($value, array_values($data), in_array('strict', $parameters));
/// ```
///
/// So a string is compared, whatever its case, with the others as PHP
/// writes them in a string, and `ignore_case` wins over `strict` for it. A
/// value that is not a string (a number, a bool, null, an object) is
/// compared as without `ignore_case`: by `==`, or by `===` when `strict` is
/// given too. (Laravel 12.x differs there: it has no `is_string` test, and
/// compares the string form of every value.)
///
/// Adapted from the test of the same name on the 1.x line, which follows
/// Laravel 12.x. The tables of PHP's answers are the ones of that file,
/// generated with PHP 8.4.28 according to it and not run again here; the
/// rows of a string are used as they are, the rows of another value are
/// checked against plain `distinct` and `distinct:strict` instead. Laravel
/// itself was not run for this file: what it decides is in
/// `distinct_in_array_golden_test.dart`, and for case folding and PCRE's
/// `$` before a last line feed (`"a"` against `"a\n"`) in
/// `distinct_case_folding_golden_test.dart`.
void main() {
  final eAcute = String.fromCharCode(0xE9);
  final eAcuteUpper = String.fromCharCode(0xC9);
  final sharpS = String.fromCharCode(0xDF);
  final lone = String.fromCharCode(0xD800);
  final lone2 = String.fromCharCode(0xD801);
  final loneLow = String.fromCharCode(0xDC00);

  Future<Set<String>> failing(Object rule, List<Object?> items) async =>
      (await Validator({'items': items}, {'items.*': rule}).run()).keys.toSet();

  // The values of the parity table, in the order of its rows and columns.
  final labels = <String>[
    '1', '"1"', '1.0', 'true', 'false', 'null', '0', '"0"', '-0.0', '"-0"',
    '""', '"a"', '"A"', '"e-acute"', '"E-acute"', '1000.0', '"1e3"', '"1000"',
    '0.30000000000000004', '"0.3"', '1e20', '"1.0E+20"', '1e14', '"1.0E+14"',
    '"100000000000000"', '9007199254740993', '"sharp s"', '"SS"', //
  ];
  final values = <Object?>[
    1, '1', 1.0, true, false, null, 0, '0', -0.0, '-0', //
    '', 'a', 'A', eAcute, eAcuteUpper, 1000.0, '1e3', '1000',
    0.30000000000000004, '0.3', 1e20, '1.0E+20', 1e14, '1.0E+14',
    '100000000000000', 9007199254740993, sharpS, 'SS',
  ];

  // PHP 8.4.28 (PCRE2 10.44) according to the 1.x file, not run again
  // here: row x, column y is
  // `!empty(preg_grep('/^'.preg_quote($x, '/').'$/iu', [$y]))` for the values
  // above, in the same order. Only the rows of a string are read: for any
  // other `$x` Laravel 13 does not take this branch. `"sharp s"` and `"SS"`
  // differ: simple folding keeps the sharp s.
  const phpIgnoreCase = <String>[
    '1111000000000000000000000000',
    '1111000000000000000000000000',
    '1111000000000000000000000000',
    '1111000000000000000000000000',
    '0000110000100000000000000000',
    '0000110000100000000000000000',
    '0000001100000000000000000000',
    '0000001100000000000000000000',
    '0000000011000000000000000000',
    '0000000011000000000000000000',
    '0000110000100000000000000000',
    '0000000000011000000000000000',
    '0000000000011000000000000000',
    '0000000000000110000000000000',
    '0000000000000110000000000000',
    '0000000000000001010000000000',
    '0000000000000000100000000000',
    '0000000000000001010000000000',
    '0000000000000000001100000000',
    '0000000000000000001100000000',
    '0000000000000000000011000000',
    '0000000000000000000011000000',
    '0000000000000000000000110000',
    '0000000000000000000000110000',
    '0000000000000000000000001000',
    '0000000000000000000000000100',
    '0000000000000000000000000010',
    '0000000000000000000000000001',
  ];

  // `(string) $float` (precision = 14) of 408 doubles, printed by
  // `sprintf('%.17g')` (the double, exactly) and `(string)` (the text):
  // PHP 8.4.28 according to the 1.x file. The same doubles are rows of
  // `fixtures/php_float_string_rows.json`, written by PHP 8.4.28 for
  // `php_float_string_rows_test.dart`, with the same text.
  const phpFloats = <(double, String)>[
    (1.0e-10, '1.0E-10'),
    (9.9000000000000007e-11, '9.9E-11'),
    (1.5e-10, '1.5E-10'),
    (-1.0e-10, '-1.0E-10'),
    (1.0000000000000001e-9, '1.0E-9'),
    (9.900000000000001e-10, '9.9E-10'),
    (1.5000000000000002e-9, '1.5E-9'),
    (-1.0000000000000001e-9, '-1.0E-9'),
    (1.0e-8, '1.0E-8'),
    (9.8999999999999993e-9, '9.9E-9'),
    (1.5000000000000002e-8, '1.5E-8'),
    (-1.0e-8, '-1.0E-8'),
    (9.9999999999999995e-8, '1.0E-7'),
    (9.9e-8, '9.9E-8'),
    (1.4999999999999999e-7, '1.5E-7'),
    (-9.9999999999999995e-8, '-1.0E-7'),
    (9.9999999999999995e-7, '1.0E-6'),
    (9.9000000000000005e-7, '9.9E-7'),
    (1.5e-6, '1.5E-6'),
    (-9.9999999999999995e-7, '-1.0E-6'),
    (1.0000000000000001e-5, '1.0E-5'),
    (9.9000000000000001e-6, '9.9E-6'),
    (1.5000000000000002e-5, '1.5E-5'),
    (-1.0000000000000001e-5, '-1.0E-5'),
    (0.0001, '0.0001'),
    (9.9000000000000008e-5, '9.9E-5'),
    (0.00015000000000000001, '0.00015'),
    (-0.0001, '-0.0001'),
    (0.001, '0.001'),
    (0.00098999999999999999, '0.00099'),
    (0.0015, '0.0015'),
    (-0.001, '-0.001'),
    (0.01, '0.01'),
    (0.0099000000000000008, '0.0099'),
    (0.014999999999999999, '0.015'),
    (-0.01, '-0.01'),
    (0.10000000000000001, '0.1'),
    (0.099000000000000005, '0.099'),
    (0.15000000000000002, '0.15'),
    (-0.10000000000000001, '-0.1'),
    (1.0, '1'),
    (0.98999999999999999, '0.99'),
    (1.5, '1.5'),
    (-1.0, '-1'),
    (10.0, '10'),
    (9.9000000000000004, '9.9'),
    (15.0, '15'),
    (-10.0, '-10'),
    (100.0, '100'),
    (99.0, '99'),
    (150.0, '150'),
    (-100.0, '-100'),
    (1000.0, '1000'),
    (990.0, '990'),
    (1500.0, '1500'),
    (-1000.0, '-1000'),
    (10000.0, '10000'),
    (9900.0, '9900'),
    (15000.0, '15000'),
    (-10000.0, '-10000'),
    (100000.0, '100000'),
    (99000.0, '99000'),
    (150000.0, '150000'),
    (-100000.0, '-100000'),
    (1000000.0, '1000000'),
    (990000.0, '990000'),
    (1500000.0, '1500000'),
    (-1000000.0, '-1000000'),
    (10000000.0, '10000000'),
    (9900000.0, '9900000'),
    (15000000.0, '15000000'),
    (-10000000.0, '-10000000'),
    (100000000.0, '100000000'),
    (99000000.0, '99000000'),
    (150000000.0, '150000000'),
    (-100000000.0, '-100000000'),
    (1000000000.0, '1000000000'),
    (990000000.0, '990000000'),
    (1500000000.0, '1500000000'),
    (-1000000000.0, '-1000000000'),
    (10000000000.0, '10000000000'),
    (9900000000.0, '9900000000'),
    (15000000000.0, '15000000000'),
    (-10000000000.0, '-10000000000'),
    (100000000000.0, '100000000000'),
    (99000000000.0, '99000000000'),
    (150000000000.0, '150000000000'),
    (-100000000000.0, '-100000000000'),
    (1000000000000.0, '1000000000000'),
    (990000000000.0, '990000000000'),
    (1500000000000.0, '1500000000000'),
    (-1000000000000.0, '-1000000000000'),
    (10000000000000.0, '10000000000000'),
    (9900000000000.0, '9900000000000'),
    (15000000000000.0, '15000000000000'),
    (-10000000000000.0, '-10000000000000'),
    (100000000000000.0, '1.0E+14'),
    (99000000000000.0, '99000000000000'),
    (150000000000000.0, '1.5E+14'),
    (-100000000000000.0, '-1.0E+14'),
    (1000000000000000.0, '1.0E+15'),
    (990000000000000.0, '9.9E+14'),
    (1500000000000000.0, '1.5E+15'),
    (-1000000000000000.0, '-1.0E+15'),
    (10000000000000000.0, '1.0E+16'),
    (9900000000000000.0, '9.9E+15'),
    (15000000000000000.0, '1.5E+16'),
    (-10000000000000000.0, '-1.0E+16'),
    (1.0e17, '1.0E+17'),
    (99000000000000000.0, '9.9E+16'),
    (1.5e17, '1.5E+17'),
    (-1.0e17, '-1.0E+17'),
    (1.0e18, '1.0E+18'),
    (9.9e17, '9.9E+17'),
    (1.5e18, '1.5E+18'),
    (-1.0e18, '-1.0E+18'),
    (1.0e19, '1.0E+19'),
    (9.9e18, '9.9E+18'),
    (1.5e19, '1.5E+19'),
    (-1.0e19, '-1.0E+19'),
    (1.0e20, '1.0E+20'),
    (9.9e19, '9.9E+19'),
    (1.5e20, '1.5E+20'),
    (-1.0e20, '-1.0E+20'),
    (1.0e21, '1.0E+21'),
    (9.9e20, '9.9E+20'),
    (1.5e21, '1.5E+21'),
    (-1.0e21, '-1.0E+21'),
    (1.0e22, '1.0E+22'),
    (9.899999999999999e21, '9.9E+21'),
    (1.5e22, '1.5E+22'),
    (-1.0e22, '-1.0E+22'),
    (0.30000000000000004, '0.3'),
    (0.33333333333333331, '0.33333333333333'),
    (0.66666666666666663, '0.66666666666667'),
    (123456789012345.0, '1.2345678901234E+14'),
    (1234567890123456.0, '1.2345678901235E+15'),
    (1.234e-5, '1.234E-5'),
    (4.9406564584124654e-324, '4.9406564584125E-324'),
    (1.7976931348623157e308, '1.7976931348623E+308'),
    (-1.7976931348623157e308, '-1.7976931348623E+308'),
    (-4.9406564584124654e-324, '-4.9406564584125E-324'),
    (99999999999999.906, '1.0E+14'),
    (99999999999999.0, '99999999999999'),
    (0.99999999999999001, '0.99999999999999'),
    (0.999999999999999, '1'),
    (9.9999999999999896e-5, '0.0001'),
    (9.9989999999999996e-5, '9.999E-5'),
    (12345678901234.0, '12345678901234'),
    (-2.5, '-2.5'),
    (0.5, '0.5'),
    (1.0e100, '1.0E+100'),
    (2.2250738585072014e-308, '2.2250738585072E-308'),
    (4.3499999999999996, '4.35'),
    (0.69999999999999996, '0.7'),
    (255.0, '255'),
    (-0.0, '-0'),
    (0.0, '0'),
    (3.14159265358979, '3.1415926535898'),
    (2.7182818284590451, '2.718281828459'),
    (123456789.12345678, '123456789.12346'),
    (6.9065301972006117e-7, '6.9065301972006E-7'),
    (8.9645787523894464e-14, '8.9645787523894E-14'),
    (-33736969346058.078, '-33736969346058'),
    (6.9577545514133547e-7, '6.9577545514134E-7'),
    (79.920391961895106, '79.920391961895'),
    (0.00018872788203355291, '0.00018872788203355'),
    (-9.6400512422621501e-13, '-9.6400512422622E-13'),
    (-9.8944911676899014, '-9.8944911676899'),
    (-2286925.9730386203, '-2286925.9730386'),
    (-1.5054543179019608e-15, '-1.505454317902E-15'),
    (1.8427240093437601e-9, '1.8427240093438E-9'),
    (7.0914567239077099e22, '7.0914567239077E+22'),
    (6.085955182596089e-5, '6.0859551825961E-5'),
    (7.079888247456349e23, '7.0798882474563E+23'),
    (-3299910336872521.0, '-3.2999103368725E+15'),
    (0.00049450815003109535, '0.0004945081500311'),
    (9.3914417183918152e-25, '9.3914417183918E-25'),
    (-5.3665433858365489e19, '-5.3665433858365E+19'),
    (-72295259978.759689, '-72295259978.76'),
    (0.14410732674603693, '0.14410732674604'),
    (4184292052.9582963, '4184292052.9583'),
    (0.035332158508399575, '0.0353321585084'),
    (8.6468172909909932e-9, '8.646817290991E-9'),
    (4694006976063.3672, '4694006976063.4'),
    (6.8148548034088941e-20, '6.8148548034089E-20'),
    (-4.7020346306739532e21, '-4.702034630674E+21'),
    (-0.0042092888412109059, '-0.0042092888412109'),
    (4.108862866232574e-17, '4.1088628662326E-17'),
    (-2.8045351150466756e-24, '-2.8045351150467E-24'),
    (-61997565921.394882, '-61997565921.395'),
    (5.7049010818381335e-19, '5.7049010818381E-19'),
    (0.00045286007786768493, '0.00045286007786768'),
    (-556221452.33499885, '-556221452.335'),
    (-1.6445902351497628e-25, '-1.6445902351498E-25'),
    (9.0976367379062055e-6, '9.0976367379062E-6'),
    (-2.7064957067866321e-22, '-2.7064957067866E-22'),
    (6.7892557083579049e-9, '6.7892557083579E-9'),
    (19.181877881838883, '19.181877881839'),
    (-7.0549769881437429e-7, '-7.0549769881437E-7'),
    (1.3816261027854059e-5, '1.3816261027854E-5'),
    (-18595600341724.047, '-18595600341724'),
    (-6.5276370810007851e-16, '-6.5276370810008E-16'),
    (5.6011637354275043e-11, '5.6011637354275E-11'),
    (8.1347489013032754e-20, '8.1347489013033E-20'),
    (-1849616322596.3787, '-1849616322596.4'),
    (4.3663967281423502e-14, '4.3663967281424E-14'),
    (4494301226220.2334, '4494301226220.2'),
    (757486832122.07947, '757486832122.08'),
    (-4.9394236360394495e-11, '-4.9394236360394E-11'),
    (-8.1016735509511422e19, '-8.1016735509511E+19'),
    (-95083580.066023201, '-95083580.066023'),
    (7595011995916725.0, '7.5950119959167E+15'),
    (-9.1807295406147509e-25, '-9.1807295406148E-25'),
    (-0.0030655200956694411, '-0.0030655200956694'),
    (4.5437665668054324e-21, '4.5437665668054E-21'),
    (-2.1892277711020913e-23, '-2.1892277711021E-23'),
    (921743696658752.75, '9.2174369665875E+14'),
    (7529103.9093998745, '7529103.9093999'),
    (-684161935.1805011, '-684161935.1805'),
    (5.5377963672102404e23, '5.5377963672102E+23'),
    (-3.7396400900276568e19, '-3.7396400900277E+19'),
    (-3.0452273613983889e-12, '-3.0452273613984E-12'),
    (2.9777938146040748e-22, '2.9777938146041E-22'),
    (6.7461372412490363e-16, '6.746137241249E-16'),
    (834.79951714854667, '834.79951714855'),
    (0.0053974497678677784, '0.0053974497678678'),
    (18678222605343.078, '18678222605343'),
    (2.1012116354430145e-21, '2.101211635443E-21'),
    (-9685.8348695960976, '-9685.8348695961'),
    (-400.44905236011789, '-400.44905236012'),
    (240106363100980.59, '2.4010636310098E+14'),
    (-1751766642905663.0, '-1.7517666429057E+15'),
    (-5.0580265349978707e17, '-5.0580265349979E+17'),
    (-3037.2400321239793, '-3037.240032124'),
    (-7.1505684112899797, '-7.15056841129'),
    (8885151.3056481034, '8885151.3056481'),
    (7.8665472068202437e20, '7.8665472068202E+20'),
    (-61580393738849.281, '-61580393738849'),
    (-0.013164809664322442, '-0.013164809664322'),
    (417456.80017278384, '417456.80017278'),
    (-5.6577375334025073e22, '-5.6577375334025E+22'),
    (-3.2840155201423987e22, '-3.2840155201424E+22'),
    (2.770474614468624e-14, '2.7704746144686E-14'),
    (9.7041679861509091e-19, '9.7041679861509E-19'),
    (8.255106132596316e-6, '8.2551061325963E-6'),
    (-59881101800073448.0, '-5.9881101800073E+16'),
    (850.93470213512637, '850.93470213513'),
    (3.2268436943305865e25, '3.2268436943306E+25'),
    (-4.9567933534070821e-12, '-4.9567933534071E-12'),
    (3.0026778955956352e17, '3.0026778955956E+17'),
    (239277685.40535012, '239277685.40535'),
    (-0.03073794731438996, '-0.03073794731439'),
    (-86062841800070.766, '-86062841800071'),
    (-1.7169443991579786e17, '-1.716944399158E+17'),
    (3.4090847305064481e-21, '3.4090847305064E-21'),
    (-0.075093260922046975, '-0.075093260922047'),
    (-20011934987274900.0, '-2.0011934987275E+16'),
    (-0.84604653043022682, '-0.84604653043023'),
    (1718768355771325.5, '1.7187683557713E+15'),
    (1162.2756487514246, '1162.2756487514'),
    (-4.7383404964294009e-8, '-4.7383404964294E-8'),
    (-66622229030645.555, '-66622229030646'),
    (-9.5440368096083576e22, '-9.5440368096084E+22'),
    (0.03194036342759634, '0.031940363427596'),
    (-30711593772616.047, '-30711593772616'),
    (-8.5410527771064337e-17, '-8.5410527771064E-17'),
    (3.1083029597570663e23, '3.1083029597571E+23'),
    (2.8464414248459235e19, '2.8464414248459E+19'),
    (-5.8595571531260187e-6, '-5.859557153126E-6'),
    (-6.7136741931148217e-16, '-6.7136741931148E-16'),
    (88116980436312496.0, '8.8116980436312E+16'),
    (-0.65158658127839986, '-0.6515865812784'),
    (4.2257208876431552e17, '4.2257208876432E+17'),
    (3.0599913588073064e-25, '3.0599913588073E-25'),
    (-13953399399273750.0, '-1.3953399399274E+16'),
    (3.3345795564048829e18, '3.3345795564049E+18'),
    (-5.1362486514897308, '-5.1362486514897'),
    (-7.3017329295639561e21, '-7.301732929564E+21'),
    (-3.7118409968502076e-16, '-3.7118409968502E-16'),
    (-1.943284182782883e-13, '-1.9432841827829E-13'),
    (-5.9723150282969303e18, '-5.9723150282969E+18'),
    (-2.803101750930353e17, '-2.8031017509304E+17'),
    (952308.46835873474, '952308.46835873'),
    (-5.7747692027011744e19, '-5.7747692027012E+19'),
    (-0.00060540902377358131, '-0.00060540902377358'),
    (-8.0772253834070759e-13, '-8.0772253834071E-13'),
    (-8.3460396609017807e-20, '-8.3460396609018E-20'),
    (1.4502224668162981e-17, '1.4502224668163E-17'),
    (8.9518051468542809e-18, '8.9518051468543E-18'),
    (39178695641075584.0, '3.9178695641076E+16'),
    (5.4063893735438533e-21, '5.4063893735439E-21'),
    (1.0103712431203441e-15, '1.0103712431203E-15'),
    (-1.8165599446820839e-11, '-1.8165599446821E-11'),
    (632651206959342.25, '6.3265120695934E+14'),
    (-2.2861532956762957e-5, '-2.2861532956763E-5'),
    (2.198113212919847e-10, '2.1981132129198E-10'),
    (1.3287356818694324e-18, '1.3287356818694E-18'),
    (0.000285742118156395, '0.0002857421181564'),
    (-4.6923270917927499e-12, '-4.6923270917927E-12'),
    (9.1777317822807138e-13, '9.1777317822807E-13'),
    (-1.9721351712812369e-25, '-1.9721351712812E-25'),
    (-9.4846306031032612e20, '-9.4846306031033E+20'),
    (-3.9746528803252858e-16, '-3.9746528803253E-16'),
    (-3.5484938558882539e20, '-3.5484938558883E+20'),
    (1.2479573070294957e-5, '1.2479573070295E-5'),
    (4.7944679999698272e-15, '4.7944679999698E-15'),
    (7.820555997463201e23, '7.8205559974632E+23'),
    (-1.5956770021448272e-22, '-1.5956770021448E-22'),
    (5.4988767935423539e18, '5.4988767935424E+18'),
    (-4.8464413736231815e-11, '-4.8464413736232E-11'),
    (9.0315060531867225e-8, '9.0315060531867E-8'),
    (9.5086983998812271e-15, '9.5086983998812E-15'),
    (-6.344177479550325e-9, '-6.3441774795503E-9'),
    (5.620392936105091e-19, '5.6203929361051E-19'),
    (-4194009.7381332936, '-4194009.7381333'),
    (-27752278744.127735, '-27752278744.128'),
    (3.5109184964145158e-9, '3.5109184964145E-9'),
    (-3.5652464807803029e-23, '-3.5652464807803E-23'),
    (7.533491953058863e-21, '7.5334919530589E-21'),
    (92.416948607385606, '92.416948607386'),
    (357338278176475.0, '3.5733827817648E+14'),
    (3573382781764750.0, '3.5733827817648E+15'),
    (35733827817647500.0, '3.5733827817648E+16'),
    (790530479723775.0, '7.9053047972378E+14'),
    (7905304797237750.0, '7.9053047972378E+15'),
    (79053047972377504.0, '7.9053047972378E+16'),
    (374135063649955.0, '3.7413506364996E+14'),
    (3741350636499550.0, '3.7413506364996E+15'),
    (37413506364995504.0, '3.7413506364996E+16'),
    (481987668468715.0, '4.8198766846872E+14'),
    (4819876684687150.0, '4.8198766846872E+15'),
    (48198766846871504.0, '4.8198766846872E+16'),
    (526884181292445.0, '5.2688418129244E+14'),
    (5268841812924450.0, '5.2688418129244E+15'),
    (52688418129244496.0, '5.2688418129244E+16'),
    (978684707219345.0, '9.7868470721934E+14'),
    (9786847072193450.0, '9.7868470721934E+15'),
    (97868470721934496.0, '9.7868470721934E+16'),
    (339499579592405.0, '3.3949957959240E+14'),
    (218435439865425.0, '2.1843543986542E+14'),
    (143235823643785.0, '1.4323582364378E+14'),
    (720357367103115.0, '7.2035736710312E+14'),
    (881115968072365.0, '8.8111596807236E+14'),
    (169434526001915.0, '1.6943452600192E+14'),
    (962184935986365.0, '9.6218493598636E+14'),
    (407925362330355.0, '4.0792536233036E+14'),
    (745778090826185.0, '7.4577809082618E+14'),
    (429457191646915.0, '4.2945719164692E+14'),
    (942832391731645.0, '9.4283239173164E+14'),
    (686289058297015.0, '6.8628905829702E+14'),
    (257032619716085.0, '2.5703261971608E+14'),
    (278872144639255.0, '2.7887214463926E+14'),
    (155334889766355.0, '1.5533488976636E+14'),
    (633456111000965.0, '6.3345611100096E+14'),
    (567587788229685.0, '5.6758778822968E+14'),
    (920240594180625.0, '9.2024059418062E+14'),
    (100000000000005.0, '1.0000000000000E+14'),
    (100000000000015.0, '1.0000000000002E+14'),
    (200000000000005.0, '2.0000000000000E+14'),
    (999999999999995.0, '1.0E+15'),
    (100000000000025.0, '1.0000000000002E+14'),
    (100000000000045.0, '1.0000000000004E+14'),
    (12345678901234.5, '12345678901234'),
    (12345678901235.5, '12345678901236'),
    (1234567890123.25, '1234567890123.2'),
    (1234567890123.75, '1234567890123.8'),
    (123456789012.125, '123456789012.12'),
    (533169327574.125, '533169327574.12'),
    (562106921.796875, '562106921.79688'),
    (78040094426514.5, '78040094426514'),
    (8421153094647.25, '8421153094647.2'),
    (6952535529.90625, '6952535529.9062'),
    (750759479630.625, '750759479630.62'),
    (7577992330589.25, '7577992330589.2'),
    (384359927.859375, '384359927.85938'),
    (446362099.390625, '446362099.39062'),
    (9617578099.53125, '9617578099.5312'),
    (219511503.421875, '219511503.42188'),
    (2630610271691.75, '2630610271691.8'),
    (85096528739.9375, '85096528739.938'),
    (439751668.078125, '439751668.07812'),
    (10706467433.5625, '10706467433.562'),
    (37557786514.1875, '37557786514.188'),
    (91886046038.4375, '91886046038.438'),
    (676331921.390625, '676331921.39062'),
    (5400629147.21875, '5400629147.2188'),
    (22422963542.6875, '22422963542.688'),
    (3978662953.53125, '3978662953.5312'),
    (424327628284.625, '424327628284.62'),
    (7247626705604.25, '7247626705604.2'),
    (759657208.421875, '759657208.42188'),
    (2039950352.90625, '2039950352.9062'),
    (4494942408.78125, '4494942408.7812'),
    (54991204298.0625, '54991204298.062'),
    (439149690.796875, '439149690.79688'),
    (41353960784964.5, '41353960784964'),
    (41185894030.0625, '41185894030.062'),
    (6007677900.90625, '6007677900.9062'),
    (922558132.171875, '922558132.17188'),
    (50713368567.3125, '50713368567.312'),
    (179873803711.875, '179873803711.88'),
    (8148136871.90625, '8148136871.9062'),
    (205742099.078125, '205742099.07812'),
    (4939288693.90625, '4939288693.9062'),
    (688026326965.625, '688026326965.62'),
    (75276624513.1875, '75276624513.188'),
    (4704475763.84375, '4704475763.8438'),
  ];

  group('the string form of a PHP value', () {
    // The text is a string, so it is compared with the float as PHP writes
    // it. The float itself is compared by `==` (see the header): equal to
    // the text only when the text reads back as the same number.
    test('a string equals a float as PHP writes it', () async {
      expect(phpFloats.length, greaterThanOrEqualTo(300));
      for (final (f, text) in [
        ...phpFloats,
        (double.nan, 'NAN'),
        (double.infinity, 'INF'),
        (double.negativeInfinity, '-INF'),
      ]) {
        expect(
          await failing('distinct:ignore_case', [f, text]),
          contains('items.1'),
          reason: '$f is "$text"',
        );
        expect(
          await failing('distinct:ignore_case', [f, '${text}x']),
          isEmpty,
          reason: '$f is not "${text}x"',
        );
      }
    });

    test('the boundaries of the fixed notation', () async {
      // The decimal exponent, after rounding to 14 digits, from -4 to 13 is
      // written fixed, any other with E (PHP 8.4.28 according to the 1.x
      // file).
      for (final (f, text) in <(double, String)>[
        (0.0001, '0.0001'),
        (9.9999e-5, '9.9999E-5'),
        (1e-5, '1.0E-5'),
        (99999999999999.0, '99999999999999'),
        (1e14, '1.0E+14'),
        (99999999999999.9, '1.0E+14'),
        (0.999999999999999, '1'),
        (9.99999999999999e-5, '0.0001'),
      ]) {
        expect(
          await failing('distinct:ignore_case', [f, text]),
          contains('items.1'),
          reason: '$f is "$text"',
        );
      }
    });
  });

  group('every ordered pair', () {
    // [plain] is the same rule without `ignore_case`: what decides for a
    // value that is not a string.
    Future<void> check(Object rule, Object plain) async {
      expect(phpIgnoreCase.length, values.length);
      for (var x = 0; x < values.length; x++) {
        expect(phpIgnoreCase[x].length, values.length);
        for (var y = 0; y < values.length; y++) {
          final pair = [values[x], values[y]];
          final bool expected;
          if (values[x] == '') {
            // The validator does not run a rule on an empty string.
            expected = false;
          } else if (values[x] is String) {
            expected = phpIgnoreCase[x][y] == '1';
          } else {
            expected = (await failing(plain, pair)).contains('items.0');
          }
          final errors = await failing(rule, pair);
          expect(
            errors.contains('items.0'),
            expected,
            reason: '${labels[x]} beside ${labels[y]} under $rule',
          );
        }
      }
    }

    test(
      'distinct:ignore_case',
      () => check('distinct:ignore_case', 'distinct'),
    );
    test(
      'distinct:strict,ignore_case',
      () => check('distinct:strict,ignore_case', 'distinct:strict'),
    );
    test(
      'distinct:ignore_case,strict',
      () => check('distinct:ignore_case,strict', 'distinct:strict'),
    );
    test('Rules.distinct(ignoreCase: true, strict: true)', () async {
      await check(
        Rules.distinct(ignoreCase: true, strict: true),
        Rules.distinct(strict: true),
      );
      await check(Rules.distinct(ignoreCase: true), Rules.distinct());
    });

    test('with both, a string ignores case and a number is strict', () async {
      for (final rule in <Object>[
        'distinct:strict,ignore_case',
        'distinct:ignore_case,strict',
        Rules.distinct(strict: true, ignoreCase: true),
      ]) {
        // The string is compared with the others as text: `"1"` is `1`.
        // The number is compared by `===`: `1` is not `"1"`.
        expect(await failing(rule, [1, '1']), {'items.1'}, reason: '$rule');
        expect(await failing(rule, ['1', 1]), {'items.0'}, reason: '$rule');
        expect(await failing(rule, [1, 1.0]), isEmpty, reason: '$rule');
        expect(await failing(rule, [1, 1]), {
          'items.0',
          'items.1',
        }, reason: '$rule');
        expect(await failing(rule, ['a', 'A']), {
          'items.0',
          'items.1',
        }, reason: '$rule');
      }
    });

    test('alone, a value that is not a string is compared by ==', () async {
      // `true == "a"` in PHP, and `"a"` is not the text `1`.
      expect(await failing('distinct:ignore_case', [true, 'a']), {'items.0'});
      // `0 == -0.0`, and `"0"` is not `"-0"`.
      expect(await failing('distinct:ignore_case', [0, -0.0]), {
        'items.0',
        'items.1',
      });
      expect(await failing('distinct:ignore_case', ['0', -0.0]), {'items.1'});
      // `1000.0 == "1e3"`, and `"1e3"` is not the text `1000`.
      expect(await failing('distinct:ignore_case', [1000.0, '1e3']), {
        'items.0',
      });
    });
  });

  group('lists, maps and objects', () {
    final rules = [
      'distinct:ignore_case',
      'distinct:strict,ignore_case',
      'distinct:ignore_case,strict',
    ];
    Future<void> same(List<Object?> items, Set<String> expected) async {
      for (final rule in rules) {
        expect(await failing(rule, items), expected, reason: '$rule $items');
      }
    }

    // A list or map that is not empty is not one of the values compared
    // (`Arr::dot` walks into it), so two of them are never duplicates,
    // whatever they hold. Where one is the value of the rule itself and a
    // string is among the others, Laravel has no answer (`preg_grep` warns
    // on an array, the request fails): here nothing is equal to it.
    test('a list or a map that is not empty is never a duplicate', () async {
      await same([
        [1, 2],
        '[1, 2]',
      ], {});
      await same([
        [1, 2],
        ['1', '2'],
      ], {});
      await same([
        [1, 2],
        ['1, 2'],
      ], {});
      await same([
        {'a': 1},
        {'a': '1'},
      ], {});
      await same([
        {'a': 1},
        '{a: 1}',
      ], {});
      await same([
        [1, 2],
        [1, 2],
      ], {});
      await same([
        {
          'a': 1,
          'b': [2],
        },
        {
          'a': 1,
          'b': [2],
        },
      ], {});
      await same([
        ['x'],
        {'0': 'x'},
      ], {});
      await same([
        ['x'],
        {'1': 'x'},
      ], {});
    });

    test('an empty list equals an empty map', () async {
      await same([<Object?>[], <String, Object?>{}], {'items.0', 'items.1'});
    });

    test('an unpaired surrogate is compared exactly', () async {
      await same([lone, lone], {'items.0', 'items.1'});
      await same([lone, lone2], {});
      await same([lone, loneLow], {});
      await same(['a$lone', 'A$lone'], {});
      await same(['a$lone', 'a$lone'], {'items.0', 'items.1'});
      // Text that looks like a list or a map is still text.
      await same([lone, '[1, 2]'], {});
      await same([
        [lone],
        '[$lone]',
      ], {});
      await same([
        [1, 2],
        '[1, 2]$lone',
      ], {});
    });

    test('a string that looks like a list or a map is a string', () async {
      await same([
        [1],
        'a1{s1:0i1;}',
      ], {});
      await same([
        {'a': 1},
        'a1{s1:ai1;}',
      ], {});
      await same([<Object?>[], 'a0{}'], {});
      await same(['u$lone', lone], {});
      await same(['za0{}', <Object?>[]], {});
    });

    test('two files are never equal; one file is equal to itself', () async {
      UploadedFile file() => UploadedFile.fake.withContent('a.txt', 'x');
      await same([file(), file()], {});
      final one = file();
      await same([one, one], {'items.0', 'items.1'});
    });
  });

  group('the parameters', () {
    test('ignore_case in any position, and the API', () async {
      for (final rule in <Object>[
        'distinct:ignore_case',
        'distinct:x,ignore_case',
        'distinct: ignore_case',
        'distinct:ignore_case,x',
        Rules.distinct(ignoreCase: true),
      ]) {
        expect(await failing(rule, ['a', 'A']), {
          'items.0',
          'items.1',
        }, reason: '$rule');
      }
      for (final rule in <Object>[
        'distinct',
        'distinct:IGNORE_CASE',
        'distinct:strict',
        'distinct:foo',
        Rules.distinct(),
      ]) {
        expect(await failing(rule, ['a', 'A']), isEmpty, reason: '$rule');
      }
      expect(const DistinctRule(ignoreCase: true).ignoreCase, isTrue);
      expect(const DistinctRule().ignoreCase, isFalse);
    });

    test('Unicode: simple folding, as PHP /iu', () async {
      expect(await failing('distinct:ignore_case', [eAcute, eAcuteUpper]), {
        'items.0',
        'items.1',
      });
      expect(await failing('distinct:ignore_case', [sharpS, 'SS']), isEmpty);
      expect(await failing('distinct:ignore_case', ['straSSe', 'strasse']), {
        'items.0',
        'items.1',
      });
    });

    // `preg_grep('/^'.preg_quote($value, '/').'$/iu', $data)`, as in the
    // header: PCRE's `$` is the end of the text or the place before a last
    // line feed, so an item is reported when another one is its text, or
    // its text and one line feed. The pairs are rows of the golden
    // (`distinct_case_folding_golden_test.dart`, recorded with Laravel
    // 13.44.1, which also holds lists of up to six such items); the longer
    // lists here follow from the expression and were not run in Laravel.
    test('a last line feed, as the dollar of PCRE', () async {
      const rule = 'distinct:ignore_case';
      expect(await failing(rule, ['a', 'a\n']), {'items.0'});
      expect(await failing(rule, ['a\n', 'a']), {'items.1'});
      expect(await failing(rule, ['a\n', 'A\n']), {'items.0', 'items.1'});
      expect(await failing(rule, ['a\n', 'a\n\n']), {'items.0'});
      expect(await failing(rule, ['a', 'a\n\n']), isEmpty);
      expect(await failing(rule, ['a', 'a\r\n']), isEmpty);
      expect(await failing(rule, ['a', 'b', 'A\n']), {'items.0'});
      // Never against itself, with or without the line feed.
      expect(await failing(rule, ['a']), isEmpty);
      expect(await failing(rule, ['a\n']), isEmpty);
      expect(await failing(rule, ['a\n', 'b', 'c\n\n']), isEmpty);
      // Each item against every other one.
      expect(await failing(rule, ['a\n', 'a', 'A']), {'items.1', 'items.2'});
      expect(await failing(rule, ['a', 'a\n', 'A\n']), {
        'items.0',
        'items.1',
        'items.2',
      });
      expect(await failing(rule, ['a\n', 'a\n\n', 'a\n\n\n']), {
        'items.0',
        'items.1',
      });
      // Texts also where both read as one number.
      expect(await failing(rule, ['1', '1\n']), {'items.0'});
      expect(await failing(rule, ['1.5\n', '1.5']), {'items.1'});
      // Folded first: the capital sigma is the small one.
      expect(
        await failing(rule, [
          String.fromCharCode(0x3A3),
          '${String.fromCharCode(0x3C3)}\n',
        ]),
        {'items.0'},
      );
      // Without ignore_case nothing of this: the texts differ.
      expect(await failing('distinct', ['a', 'a\n']), isEmpty);
      expect(await failing('distinct:strict', ['a', 'a\n']), isEmpty);
    });

    test('plain distinct and distinct:strict', () async {
      expect(await failing('distinct', ['a', 'A']), isEmpty);
      // `1 == "1" == 1.0` in PHP.
      expect(await failing('distinct', [1, '1', 1.0]), {
        'items.0',
        'items.1',
        'items.2',
      });
      expect(await failing('distinct:strict', [1, '1', 1.0]), isEmpty);
      expect(await failing('distinct:strict', ['a', 'A']), isEmpty);
      expect(await failing('distinct:ignore_case', [1, '1', 1.0, true]), {
        'items.0',
        'items.1',
        'items.2',
        'items.3',
      });
    });

    test('the values are the ones of the whole pattern', () async {
      Future<Set<String>> run(
        Map<String, Object?> data,
        String pattern,
      ) async => (await Validator(data, {
        pattern: 'distinct:ignore_case',
      }).run()).keys.toSet();
      // Across the parents, as Laravel's `getDistinctValues`.
      expect(
        await run({
          'a': [
            {
              'items': [
                {'id': 'x'},
                {'id': 'X'},
              ],
            },
            {
              'items': [
                {'id': 'X'},
              ],
            },
          ],
        }, 'a.*.items.*.id'),
        {'a.0.items.0.id', 'a.0.items.1.id', 'a.1.items.0.id'},
      );
      expect(
        await run({
          'items': [
            {'id': 'x'},
            {'id': 'X'},
            {'name': 'x'},
          ],
        }, 'items.*.id'),
        {'items.0.id', 'items.1.id'},
      );
    });
  });

  group('the work is linear', () {
    const rules = {'items.*': 'distinct:ignore_case'};

    Future<int> micros(List<Object?> items, {int times = 1}) async {
      final watch = Stopwatch()..start();
      for (var i = 0; i < times; i++) {
        await Validator({'items': items}, rules).run();
      }
      return watch.elapsedMicroseconds;
    }

    // How many times as long the large list takes as the small one, a
    // quarter of its size. The small list is validated four times in one
    // timed span, so the two spans are about as long and a busy machine
    // takes about as much from each. Timed once under load, the small list
    // often took no longer than on an idle machine, half its usual time
    // under that load, and the large list rarely did: that is how the
    // ratio passed 10 (#583). A first run of each warms the code up; then
    // the fastest of five spans of each, taken in turns.
    Future<({double ratio, String spans})> growth(
      List<Object?> small,
      List<Object?> large,
    ) async {
      await micros(small);
      await micros(large);
      var few = 1 << 62;
      var many = 1 << 62;
      for (var run = 0; run < 5; run++) {
        few = min(few, await micros(small, times: 4));
        many = min(many, await micros(large));
      }
      return (ratio: 4 * many / few, spans: '$few/$many');
    }

    final zhe = String.fromCharCode(0x416);
    final ya = String.fromCharCode(0x42F);
    final shapes = <String, Object? Function(int)>{
      'ASCII strings of 200 chars': (i) =>
          'Ab${'x' * 150}$i'.padRight(200, 'Z'),
      'non-ASCII strings of 200 chars': (i) =>
          '$eAcuteUpper${zhe * 150}$i'.padRight(200, ya),
      'lone-surrogate strings': (i) => '${'a' * 100}$lone$i',
      'doubles': (i) => i * 0.37 + 1e-3,
    };
    for (final MapEntry(:key, :value) in shapes.entries) {
      test(
        '$key: four times the items take less than 10 times as long',
        () async {
          final small = [for (var i = 0; i < 2500; i++) value(i)];
          final large = [for (var i = 0; i < 10000; i++) value(i)];
          var (:ratio, :spans) = await growth(small, large);
          final attempts = [spans];
          // A busy runner can still slow one span more than the other:
          // after a short pause, measure again, twice at most, as the ReDoS
          // check of security_test.dart does. Quadratic work is over the
          // bound on every attempt, so it still fails.
          for (var attempt = 0; attempt < 2 && ratio >= 10; attempt++) {
            await Future<void>.delayed(const Duration(milliseconds: 200));
            (:ratio, :spans) = await growth(small, large);
            attempts.add(spans);
          }
          // Linear work is 4 times, quadratic 16.
          expect(
            ratio,
            lessThan(10),
            reason:
                'µs for 4 x 2 500 items/10 000 items, each attempt: '
                '${attempts.join(', ')}',
          );
        },
      );
    }
  });
}
