# Writes xlwt_workbook.xls, the fixture of xls_reader_test.dart:
#   python3 -m venv venv && venv/bin/pip install xlwt==1.3.0
#   venv/bin/python xlwt_workbook.py xlwt_workbook.xls
import datetime, sys, xlwt
out = sys.argv[1]
wb = xlwt.Workbook(encoding='utf-8')
date_style = xlwt.easyxf(num_format_str='yyyy-mm-dd')
s = wb.add_sheet('Students')
rows = [
    ['Name', 'Score', 'Passed', 'Born', 'Note'],
    ['Ani', 91, True, datetime.date(2001, 5, 17), 'ok'],
    ['Budi', 72.5, False, datetime.date(1999, 12, 31), None],
    ['Siti Ñúñez 漢字 😀', -3, None, None, 'line\nbreak'],
]
for r, row in enumerate(rows):
    for c, v in enumerate(row):
        if v is None:
            continue
        if isinstance(v, datetime.date):
            s.write(r, c, v, date_style)
        else:
            s.write(r, c, v)
# Row 6 (index 5): a value in column D only; row 5 left empty.
s.write(5, 3, 'only D')
# Numbers: RK integers, RK hundredths, a whole number too large for RK, small floats.
nums = [0, 1, -1, 536870911, -536870912, 536870912, 1234567890123, 0.01, 12.34, 1e-10, -2.5, 3.0]
for c, v in enumerate(nums):
    s.write(7, c, v)
s.write(8, 0, xlwt.Formula('1+1'))
second = wb.add_sheet('Many strings')
for i in range(1000):
    second.write(i, 0, 'string number %d é' % i)
second.write(0, 1, 'x' * 10000)
second.write(1, 1, 'ü' * 5000 + '漢' * 5000)
wb.add_sheet('Empty')
wb.save(out)
